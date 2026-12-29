// API: AgentOSAdapters.ClaudeCodeRuntime(executable:now:) conforms to AgentRuntime.
// Its injectable monotonic clock drives the request deadline, including an active process.
// AgentRuntimeResult reports Claude's identity, effective settings and RunUsage; an
// unapplied effort has no effective value and is explained in AgentRunSettings.fallback.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

@Suite struct GH_264Tests {
    @Test("AC1: Claude Code's identity comes from --version, with unknown for a failed or unreadable probe",
          arguments: VersionProbe.allCases)
    fileprivate func reportsClaudeCodeIdentity(probe: VersionProbe) async throws {
        let files = try Fixture(version: probe.command)
        defer { files.remove() }
        let runtime: any AgentRuntime = files.runtime()

        #expect(runtime.name == "claude-code")
        let version = try await withHangGuard("Claude Code version probe returns") { runtime.version(in: files.worktree) }
        #expect(version == probe.version)
        let result = try await files.run(runtime, files.request())

        #expect(result.outcome == .finished)
        #expect(result.runtimeName == "claude-code")
        #expect(result.runtimeVersion == (probe.version ?? "unknown"))
    }

    @Test("AC2: the configured executable gets the prompt, working directory, model and permission arguments")
    func launchesWithTheRequestedArguments() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let request = files.request(model: "sonnet")

        let result = try await files.run(files.runtime(), request)

        #expect(result.outcome == .finished)
        let argv = try files.arguments()
        #expect(argv.contains("-p"))
        #expect(argv.contains(request.prompt), "The prompt must stay one argument, including quotes and newlines")
        let cwd = try files.text("cwd").trimmingCharacters(in: .newlines)
        #expect(URL(filePath: cwd, directoryHint: .isDirectory).resolvingSymlinksInPath().path
                == request.workingDirectory.resolvingSymlinksInPath().path)
        #expect(Self.values(for: ["--add-dir"], in: argv).sorted()
                == request.extraReadableDirectories.map(\.path).sorted())
        #expect(Self.values(for: ["--model"], in: argv, multiple: false) == ["sonnet"])

        let denials = Self.values(for: ["--disallowedTools", "--disallowed-tools"], in: argv)
            .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        #expect(denials.contains("Bash(git push *)") || denials.contains("Bash(git push:*)"),
                "The Bash rule must cover git push with arguments as well as the bare command")
        #expect(denials.contains("Write"), "A whole-tool write denial must be mapped to Claude Code's spelling")
        for path in request.protectedPaths {
            let absolutePath = request.workingDirectory.appending(path: path).path
            for tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] {
                let patterns = [path, "./\(path)", "/\(path)", "/\(absolutePath)"].map { "\(tool)(\($0))" }
                #expect(denials.contains(where: patterns.contains), "Missing \(tool) denial for \(path)")
            }
        }
    }

    @Test("AC3, AC6: only the result text is returned, with USD and tokens only when reported",
          arguments: [true, false])
    func returnsFinalTextAndReportedUsage(reportsUsage: Bool) async throws {
        let report = reportsUsage ? #","total_cost_usd":0.0125,"usage":{"input_tokens":313,"output_tokens":47}"# : ""
        let files = try Fixture(body: #"""
            emit_assistant_if_streaming
            printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Final answer\n\nSecond paragraph."\#(report)}'
            """#)
        defer { files.remove() }

        let result = try await files.run(files.runtime(), files.request())

        #expect(result.outcome == .finished)
        #expect(result.output == "Final answer\n\nSecond paragraph.")
        let expected = reportsUsage ? RunUsage(costs: [.usd: 0.0125], inputTokens: 313, outputTokens: 47) : nil
        #expect(result.usage == expected)
    }

    @Test("AC3: a JSON error or nonzero exit fails with Claude Code's diagnostic",
          arguments: [true, false])
    func reportsErrorsEvenWhenOnlyOneFailureSignalIsPresent(jsonError: Bool) async throws {
        let message = jsonError ? "Claude refused the request because the account has no credits."
            : "Claude Code failed to read its credentials."
        let body = jsonError
            ? #"printf '%s\n' '{"type":"result","subtype":"success","is_error":true,"result":"\#(message)"}'"#
            : #"printf '%s\n' '\#(message)' >&2; exit 7"#
        let files = try Fixture(body: #"if [ "$model" != sonnet ]; then emit_success; exit 0; fi"# + "\n" + body)
        defer { files.remove() }

        let result = try await files.run(files.runtime(), files.request(model: "sonnet", fallbackModels: ["haiku"]))

        guard case .failed(let diagnostic) = result.outcome else {
            Issue.record("Expected a failed outcome with Claude's error text, got \(result.outcome)")
            return
        }
        #expect(diagnostic.contains(message))
        #expect(try files.text("attempted-models") == "sonnet\n", "Unrelated failures must not try another model")
    }

    @Test("AC3: a nonzero exit with an error result reports Claude's JSON diagnostic, not just stderr")
    func reportsJSONErrorWhenClaudeExitsNonzero() async throws {
        let message = "Claude could not complete the request because the account has no credits."
        let files = try Fixture(body: #"""
            printf '%s\n' 'Claude Code exited with an error.' >&2
            printf '%s\n' '{"type":"result","subtype":"success","is_error":true,"result":"\#(message)"}'
            exit 1
            """#)
        defer { files.remove() }

        let result = try await files.run(files.runtime(), files.request())

        guard case .failed(let diagnostic) = result.outcome else {
            Issue.record("Expected a failed outcome with Claude's JSON error text, got \(result.outcome)")
            return
        }
        #expect(diagnostic.contains(message), "Use the JSON result text even when Claude also writes to stderr")
    }

    @Test("AC3, AC4: the request deadline stops a running Claude process and logs the timeout")
    func stopsTheRunningProcessAtTheDeadline() async throws {
        let files = try Fixture(body: "hold_until_released")
        defer { files.remove() }
        let request = files.request(timeout: HangGuard.timeout * 2)
        let start = ContinuousClock.now
        let expire = TestGate()
        let runtime = files.runtime(now: { expire.isOpen ? start + request.timeout + .seconds(1) : start })

        let (pid, result) = try await files.observeBlocked({ try await runtime.run(request) }) { _, _ in
            expire.open()
        }

        guard case .timedOut = result.outcome else {
            Issue.record("Expected a timed-out outcome for the blocked Claude process, got \(result.outcome)")
            return
        }
        try await eventually("the timed-out Claude process is no longer running") {
            kill(pid, 0) == -1 && errno == ESRCH
        }
        let log = try files.text("live.log").lowercased()
        #expect(["timed out", "timeout", "time limit"].contains(where: log.contains))
    }

    @Test("AC4: Claude's streamed output is appended before the run ends")
    func appendsOutputToTheLiveLogWhileClaudeIsStillRunning() async throws {
        let files = try Fixture(body: Fixture.blockedStream)
        defer { files.remove() }
        let runtime = files.runtime()
        let request = files.request()

        let (_, result) = try await files.observeBlocked({ try await runtime.run(request) }) { _, finished in
            try await files.expectLiveOutput(before: finished)
            try files.releaseAgent()
        }

        #expect(result.outcome == .finished)
        #expect(result.output == "Fixture finished.")
        #expect(try files.text("live.log").hasPrefix(Fixture.priorLog))
    }

    @Test("AC5: model fallbacks try the next choice and report the selected and unavailable models")
    func retriesUnavailableModelsInOrder() async throws {
        let files = try Fixture(body: #"""
            case "$model" in
              gone|also-gone)
                printf '%s\n' "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"There's an issue with the selected model ($model). It may not exist or you may not have access to it. Run --model to pick a different model.\"}"
                exit 1 ;;
              haiku) emit_success ;;
              *) printf '%s\n' 'Unexpected model in fallback fixture' >&2; exit 2 ;;
            esac
            """#)
        defer { files.remove() }
        let request = files.request(model: "gone", fallbackModels: ["also-gone", "haiku", "unused"])

        let result = try await files.run(files.runtime(), request)

        #expect(result.outcome == .finished)
        #expect(result.output == "Fixture finished.")
        #expect(try files.text("attempted-models").split(whereSeparator: \.isNewline).map(String.init)
                == ["gone", "also-gone", "haiku"])
        #expect(result.model == "haiku")
        #expect(result.unavailableModels == ["gone", "also-gone"])
    }

    @Test("AC5: an old Claude Code version starts without the requested effort and explains why")
    func omitsUnsupportedEffortBeforeLaunching() async throws {
        let files = try Fixture(version: "printf '%s\\n' '1.0.0 (Claude Code)'")
        defer { files.remove() }
        let request = files.request(model: "sonnet", effort: .high)

        let result = try await files.run(files.runtime(), request)

        #expect(result.outcome == .finished)
        #expect(try files.text("attempted-models") == "sonnet\n", "The old CLI should only be launched once")
        #expect(try !files.arguments().contains { $0 == "--effort" || $0.hasPrefix("--effort=") })
        #expect(result.effort == nil)
        let reason = try #require(result.settings?.fallback, "Record why the effort was not applied").lowercased()
        #expect(reason.contains("effort") && (reason.contains("support") || reason.contains("version")
                                             || reason.contains("1.0.0")))
    }

    @Test("AC5: a supported Claude Code version receives and reports the requested effort without a fallback")
    func appliesSupportedEffort() async throws {
        let files = try Fixture()
        defer { files.remove() }
        let request = files.request(model: "sonnet", effort: .high)

        let result = try await files.run(files.runtime(), request)

        #expect(result.outcome == .finished)
        #expect(result.effort == .high)
        #expect(result.settings?.fallback == nil)
        #expect(Self.values(for: ["--effort"], in: try files.arguments(), multiple: false) == ["high"])
    }

    private static func values(for flags: [String], in argv: [String], multiple: Bool = true) -> [String] {
        argv.indices.flatMap { index -> [String] in
            let parts = argv[index].split(separator: "=", maxSplits: 1).map(String.init)
            guard let flag = parts.first, flags.contains(flag) else { return [] }
            if parts.count == 2 { return [parts[1]] }
            let values = argv.dropFirst(index + 1).prefix { !$0.hasPrefix("-") }
            return multiple ? Array(values) : Array(values.prefix(1))
        }
    }

    fileprivate enum VersionProbe: CaseIterable, Sendable {
        case available, unreadable, failed

        var version: String? { self == .available ? "2.7.41" : nil }

        var command: String {
            switch self {
            case .available: "printf '%s\\n' '2.7.41 (Claude Code)'"
            case .unreadable: "printf '%s\\n' 'Claude Code version not available'"
            case .failed: "printf '%s\\n' '2.7.41 (Claude Code)'; exit 17"
            }
        }
    }

    private struct Fixture: Sendable {
        static let priorLog = "Earlier harness log entry\n"
        static let liveText = "Claude is still working on the fixture."
        static let blockedStream = "emit_assistant_if_streaming\nhold_until_released\nemit_success"

        let root: URL
        let release: FileHandle
        var executable: URL { root.appending(path: "configured claude") }
        var worktree: URL { root.appending(path: "working directory") }
        var log: URL { root.appending(path: "live.log") }
        var references: [URL] { ["design files", "reference files"].map { root.appending(path: $0) } }

        init(body: String = "emit_success", version: String = "printf '%s\\n' '2.7.41 (Claude Code)'") throws {
            let scratch = ProcessInfo.processInfo.environment["GH_264_SCRATCH"].map { URL(filePath: $0) }
            root = (scratch ?? FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
                .appending(path: "GH-264-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let fifo = root.appending(path: "release").path
            guard mkfifo(fifo, 0o600) == 0 else { throw POSIXError(.EIO) }
            let fd = open(fifo, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            release = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            for directory in [worktree] + references {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data(Self.priorLog.utf8).write(to: log)
            let script = #"""
                #!/bin/sh
                set -eu
                here=$(/usr/bin/dirname "$0")
                if [ "${1:-}" = --version ]; then
                  \#(version)
                  exit 0
                fi
                printf '%s\0' "$@" > "$here/argv"
                /bin/pwd -P > "$here/cwd"
                model=default
                format=
                while [ "$#" -gt 0 ]; do
                  case "$1" in
                    --model) model="$2"; shift ;;
                    --model=*) model="${1#*=}" ;;
                    --output-format) format="$2"; shift ;;
                    --output-format=*) format="${1#*=}" ;;
                    -p) if [ "$#" -gt 1 ] && [ "${2#-}" = "$2" ]; then shift; fi ;;
                  esac
                  shift
                done
                printf '%s\n' "$model" >> "$here/attempted-models"
                case "$format" in
                  json|stream-json) ;;
                  *) printf '%s\n' 'Fixture expected a machine-readable output format' >&2; exit 2 ;;
                esac
                emit_success() {
                  printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Fixture finished."}'
                }
                emit_assistant_if_streaming() {
                  if [ "$format" = stream-json ]; then
                    printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(Self.liveText)"}]}}'
                  fi
                }
                hold_until_released() {
                  printf '%s\n' "$$" > "$here/starting-pid"
                  /bin/mv "$here/starting-pid" "$here/pid"
                  IFS= read -r line < "$here/release"
                }
                \#(body)

                """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func runtime(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> any AgentRuntime {
            AgentOSAdapters.ClaudeCodeRuntime(executable: executable.path, now: now)
        }

        func request(model: String? = nil, fallbackModels: [String?] = [], effort: ReasoningEffort? = nil,
                     timeout: Duration = HangGuard.timeout) -> AgentRuntimeRequest {
            let defaults = AgentRuntimeRequest(prompt: "Find 'these words'.\nThen write a short report.", directory: worktree)
            return AgentRuntimeRequest(
                prompt: defaults.prompt, workingDirectory: worktree, extraReadableDirectories: references,
                model: model, fallbackModels: fallbackModels, effort: effort, fallbackEfforts: [],
                deniedTools: ["git push", "write"], protectedPaths: [".env", "private/secret.txt"],
                guardRules: defaults.guardRules, timeout: timeout, log: log, silent: false)
        }

        func run(_ runtime: any AgentRuntime, _ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            try await withHangGuard("Claude Code fixture returns") { try await runtime.run(request) }
        }

        func text(_ name: String) throws -> String {
            let file = root.appending(path: name)
            try #require(FileManager.default.fileExists(atPath: file.path), "Missing fixture file: \(name)")
            return try String(contentsOf: file, encoding: .utf8)
        }

        func arguments() throws -> [String] {
            Array(try text("argv").components(separatedBy: "\0").dropLast())
        }

        func releaseAgent() throws { try release.write(contentsOf: Data("finish\n".utf8)) }

        func observeBlocked<T: Sendable>(
            _ launch: @escaping @Sendable () async throws -> T,
            inspect: (pid_t, TestGate) async throws -> Void
        ) async throws -> (pid_t, T) {
            let finished = TestGate()
            let run = Task {
                defer { finished.open() }
                return try await launch()
            }
            defer { run.cancel() }
            let pidFile = root.appending(path: "pid")
            try await eventually("Claude fixture reaches its process gate") {
                finished.isOpen || FileManager.default.fileExists(atPath: pidFile.path)
            }
            try #require(FileManager.default.fileExists(atPath: pidFile.path),
                         "Claude's runtime returned without starting the blocked process")
            let pidText = try text("pid").trimmingCharacters(in: .newlines)
            let pid = try #require(pid_t(pidText))
            try #require(pid > 1)
            try await inspect(pid, finished)
            let result = try await withHangGuard("the blocked Claude invocation returns") { try await run.value }
            return (pid, result)
        }

        func expectLiveOutput(before finished: TestGate) async throws {
            try await eventually("Claude's streamed output appears in the live log") {
                try finished.isOpen || text("live.log").contains(Self.liveText)
            }
            let live = try text("live.log")
            #expect(live.hasPrefix(Self.priorLog), "The run must append to, not replace, its log")
            #expect(live.contains(Self.liveText))
            #expect(!finished.isOpen, "Streaming output must be visible before the fixture is released")
        }

        func remove() {
            do {
                try releaseAgent()
                try release.close()
                try FileManager.default.removeItem(at: root)
            } catch {
                Issue.record("Could not clean up Claude Code fixture: \(error)")
            }
        }
    }
}
