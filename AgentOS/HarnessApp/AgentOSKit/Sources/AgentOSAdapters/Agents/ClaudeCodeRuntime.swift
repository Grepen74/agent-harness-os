import AgentOSCore
import Foundation

public struct ClaudeCodeRuntime: AgentRuntime {
    public var name: String { "claude-code" }
    private let executable: String
    private let environment: [String: String]
    private let guardStorage: URL
    private let guardCommand: URL
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(executable: String, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.init(executable: executable, environment: [:],
                  guardStorage: URL.applicationSupportDirectory.appending(path: "AgentOS", directoryHint: .isDirectory),
                  guardCommand: AgentGuardCommand.harnessExecutable, now: now)
    }

    init(executable: String, guardStorage: URL?) {
        if let guardStorage {
            self.init(executable: executable, environment: [:], guardStorage: guardStorage,
                      guardCommand: AgentGuardCommand.harnessExecutable, now: { .now })
        } else {
            self.init(executable: executable)
        }
    }

    public static func locate() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            + path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return directories.lazy.map { "\($0)/claude" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public init(executable: String, environment: [String: String], guardStorage: URL, guardCommand: URL,
                now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.executable = executable
        self.environment = environment
        self.guardStorage = guardStorage
        self.guardCommand = guardCommand
        self.now = now
    }

    public func version(in directory: URL) -> String? {
        do {
            let probe = try ProcessRunner.runSynchronously(executable, ["--version"], in: directory,
                                                           timeout: .seconds(10), environment: environment)
            return Self.version(from: probe)
        } catch {
            NSLog("Could not read the Claude Code version; recording unknown: %@", error.localizedDescription)
            return nil
        }
    }

    public func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
        let deadline = now() + request.timeout
        func log(_ message: String) {
            AgentLog.append(message, to: request.log, producedAt: .now, timeZone: .current)
        }

        let versionBudget = min(.seconds(10), now().duration(to: deadline))
        var version: String?
        if versionBudget > .zero {
            do {
                let probe = try await ProcessRunner.run(executable, ["--version"], in: request.workingDirectory,
                                                        timeout: versionBudget, deadline: deadline, now: now,
                                                        environment: environment)
                version = Self.version(from: probe)
                if version == nil { log("Could not determine the Claude Code version (exit \(probe.status)); recording unknown.") }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log("Could not read the Claude Code version; recording unknown: \(error.localizedDescription)")
            }
        }

        let runSettings: ClaudeCodeRunSettings
        do {
            runSettings = try ClaudeCodeRunSettings(request: request, environment: environment)
        } catch {
            let message = "Claude Code was not started: could not prepare run permissions: \(error) "
                + "Check Claude Code settings, then retry with harness:retry."
            log(message)
            throw WorkspaceProblem(message)
        }
        let launch = try configureGuard(for: request, version: version, runSettings: runSettings)
        let settings = try launch?.settings ?? writePermissions(runSettings, log: request.log)
        defer {
            if launch == nil {
                do { try FileManager.default.removeItem(at: settings) }
                catch { log("Could not remove the Claude Code run settings at \(settings.path): \(error)") }
            }
        }
        let result: AgentRuntimeResult
        do {
            result = try await runAgent(request, version: version, deadline: deadline, settings: settings,
                                        sourceArguments: runSettings.sourceArguments, guardRun: launch?.run)
        } catch {
            do { try recordHits(from: launch) }
            catch { AgentLog.append("Could not read Claude Code guard hits: \(error)", to: launch?.run.liveLog) }
            throw error
        }
        AgentRunRecording.current?.record(configuration: result)
        try recordHits(from: launch)
        return result
    }

    private func writePermissions(_ runSettings: ClaudeCodeRunSettings, log: URL?) throws -> URL {
        let directory = guardStorage.appending(path: "agent-settings", directoryHint: .isDirectory)
        let settings = directory.appending(path: "\(UUID().uuidString).json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try runSettings.write(to: settings)
            return settings
        } catch {
            let message = "Claude Code was not started: could not write run permissions: \(error) "
                + "Check harness storage, then retry with harness:retry."
            AgentLog.append(message, to: log)
            throw WorkspaceProblem(message)
        }
    }

    private func configureGuard(for request: AgentRuntimeRequest, version: String?,
                                runSettings: ClaudeCodeRunSettings) throws -> ClaudeCodeHookAdapter.Launch? {
        guard request.guardRules.mode != .off else { return nil }
        if let version, Self.lacksPreToolUse(version) {
            let notice = "Agent guard is off: Claude Code \(version) does not support PreToolUse hooks. "
                + "Update Claude Code to enable the guard."
            AgentRunRecording.current?.record(activity: notice)
            AgentLog.append(notice, to: request.log, producedAt: .now, timeZone: .current)
            return nil
        }

        do {
            guard FileManager.default.isExecutableFile(atPath: guardCommand.path) else {
                throw AgentFailure("Agent guard helper is missing or not executable at \(guardCommand.path).")
            }
            return try ClaudeCodeHookAdapter().configure(storage: guardStorage, command: guardCommand,
                                                         request: request, runSettings: runSettings)
        } catch {
            let message = "Claude Code was not started: could not configure the agent guard: \(error) "
                + "Check the guard helper and storage, then retry with harness:retry."
            AgentLog.append(message, to: request.log, producedAt: .now, timeZone: .current)
            throw WorkspaceProblem(message)
        }
    }

    private func recordHits(from launch: ClaudeCodeHookAdapter.Launch?) throws {
        guard let launch else { return }
        let hits = try AgentGuardCommand.readHits(at: launch.run.hitRecord)
        AgentRunRecording.current?.record(guardHits: hits)
    }

    private func runAgent(_ request: AgentRuntimeRequest, version: String?, deadline: ContinuousClock.Instant,
                          settings: URL, sourceArguments: [String], guardRun: AgentGuardRun?) async throws -> AgentRuntimeResult {
        let liveLog = guardRun?.liveLog ?? request.log
        func log(_ message: String) {
            AgentLog.append(message, to: liveLog, producedAt: .now, timeZone: .current)
        }

        let effort: ReasoningEffort?
        let effortFallback: String?
        if let requested = request.effort,
           try await !supports(requested, version: version, in: request.workingDirectory, deadline: deadline) {
            effort = nil
            effortFallback = "Claude Code version \(version ?? "unknown") does not support effort '\(requested.rawValue)'; using its default."
            if let effortFallback { log(effortFallback) }
        } else {
            effort = request.effort
            effortFallback = nil
        }

        var usage = ClaudeCodeOutput.Usage()
        var unavailableModels: [String] = []
        var tried: Set<String?> = []
        let models = ([request.model] + request.fallbackModels).filter { tried.insert($0).inserted }
        func result(_ outcome: AgentRuntimeOutcome, output: String = "", model: String? = nil,
                    appliedEffort: ReasoningEffort? = nil) -> AgentRuntimeResult {
            let modelFallback = unavailableModels.isEmpty ? nil
                : "Claude Code reported these models unavailable: \(unavailableModels.joined(separator: ", "))."
            let reasons = [modelFallback, effortFallback].compactMap { $0 }
            let settings = AgentRunSettings(model: model ?? "default", effort: appliedEffort?.rawValue ?? "default",
                                            fallback: reasons.isEmpty ? nil : reasons.joined(separator: " "))
            return AgentRuntimeResult(outcome: outcome, output: output, usage: usage.report, model: model,
                                      effort: appliedEffort, runtimeName: name, runtimeVersion: version ?? "unknown",
                                      settings: settings, unavailableModels: unavailableModels)
        }

        let timeoutMessage = "Claude Code timed out after \(request.timeout)."
        let shellNetworkEnforced = guardRun?.mode == .enforce
        for (index, model) in models.enumerated() {
            try Task.checkCancellation()
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else {
                log(timeoutMessage)
                return result(.timedOut(timeoutMessage))
            }
            log("Starting Claude Code \(version ?? "unknown") with model \(model ?? "default"), effort \(effort?.rawValue ?? "default").")

            let process: ProcessRunner.Result
            do {
                let arguments = Self.arguments(for: request, model: model, effort: effort, settings: settings,
                                               sourceArguments: sourceArguments, shellNetworkEnforced: shellNetworkEnforced)
                process = try await ProcessRunner.run(executable, arguments, in: request.workingDirectory,
                                                      timeout: remaining, deadline: deadline, now: now, log: liveLog,
                                                      environment: environment, onSpawn: {
                                                          AgentRunRecording.current?.record(network: request.network,
                                                              shellNetworkEnforced: shellNetworkEnforced)
                                                      })
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let diagnostic = "Could not run Claude Code: \(error.localizedDescription)"
                log(diagnostic)
                return result(.failed(diagnostic))
            }

            let response = ClaudeCodeOutput(process.output)
            usage.add(response.usage)
            let selectedModel = response.model ?? model
            if process.timedOut {
                log(timeoutMessage)
                return result(.timedOut(timeoutMessage), output: response.text, model: selectedModel, appliedEffort: effort)
            }
            if let failure = response.failure(exitStatus: process.status) {
                log(failure)
                if ClaudeCodeOutput.reportsUnavailableModel(failure) {
                    if let model { unavailableModels.append(model) }
                    if index + 1 < models.count {
                        log("Retrying Claude Code with model \(models[index + 1] ?? "default").")
                        continue
                    }
                }
                return result(.failed(failure), output: response.text, model: selectedModel, appliedEffort: effort)
            }
            return result(.finished, output: response.text, model: selectedModel, appliedEffort: effort)
        }
        preconditionFailure("The requested model or default is always tried first.")
    }

    static func version(from probe: ProcessRunner.Result) -> String? {
        guard probe.status == 0,
              let range = probe.output.range(of: #"\b[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\b"#,
                                             options: .regularExpression) else { return nil }
        return String(probe.output[range])
    }

    private func supports(_ effort: ReasoningEffort, version: String?, in directory: URL,
                          deadline: ContinuousClock.Instant) async throws -> Bool {
        // Claude Code 2.1.72 introduced the print-mode --effort flag.
        guard let version, let numbers = Self.versionNumbers(version),
              !numbers.lexicographicallyPrecedes([2, 1, 72]) else { return false }
        switch effort {
        case .low, .medium, .high: return true
        case .none, .minimal: return false
        case .xhigh, .max:
            // Later versions added levels independently of the flag itself.
            let budget = min(.seconds(10), now().duration(to: deadline))
            guard budget > .zero else { return false }
            do {
                let help = try await ProcessRunner.run(executable, ["--help"], in: directory,
                                                       timeout: budget, deadline: deadline, now: now,
                                                       environment: environment)
                return help.status == 0 && help.output.split(whereSeparator: \.isNewline).contains { line in
                    line.trimmingCharacters(in: .whitespaces).hasPrefix("--effort ")
                        && line.split(whereSeparator: { !$0.isLetter }).contains(Substring(effort.rawValue))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                NSLog("Could not check Claude Code's supported effort levels: %@", error.localizedDescription)
                return false
            }
        }
    }

    static func lacksPreToolUse(_ version: String) -> Bool {
        // Claude Code 1.0.38 introduced hooks.
        versionNumbers(version)?.lexicographicallyPrecedes([1, 0, 38]) == true
    }

    private static func versionNumbers(_ version: String) -> [Int]? {
        let numbers = version.split(whereSeparator: { $0 == "-" || $0 == "+" }).first?
            .split(separator: ".").compactMap { Int($0) }
        return numbers?.count == 3 ? numbers : nil
    }

    private static func arguments(for request: AgentRuntimeRequest, model: String?, effort: ReasoningEffort?,
                                  settings: URL, sourceArguments: [String], shellNetworkEnforced: Bool) -> [String] {
        var arguments = ["-p", "--output-format", "stream-json", "--verbose", "--settings", settings.path]
        arguments += sourceArguments
        if let model { arguments += ["--model", model] }
        if let effort { arguments += ["--effort", effort.rawValue] }
        for directory in request.extraReadableDirectories { arguments += ["--add-dir", directory.path] }
        let denials = disallowedTools(request, shellNetworkEnforced: shellNetworkEnforced)
        if !denials.isEmpty { arguments += ["--disallowedTools"] + denials }
        return arguments + ["--", request.prompt]
    }

    private static func disallowedTools(_ request: AgentRuntimeRequest, shellNetworkEnforced: Bool) -> [String] {
        let writers = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
        var denials = request.deniedTools.flatMap { tool -> [String] in
            switch tool {
            case "write": return writers
            case "shell", "bash", "Bash": return ["Bash"]
            case "network installs":
                return AgentToolDenials.networkInstallCommands(shellNetworkEnforced: shellNetworkEnforced)
                    .map { "Bash(\($0):*)" }
            case let pattern where pattern.hasPrefix("shell(") && pattern.hasSuffix(")"):
                return ["Bash(\(pattern.dropFirst(6).dropLast()):*)"]
            case let pattern where pattern.hasPrefix("write(") && pattern.hasSuffix(")"):
                return writeDenials(for: String(pattern.dropFirst(6).dropLast()), tools: writers)
            case let pattern where pattern.contains("("): return [pattern]
            case let name where writers.contains(name) || ["Read", "Glob", "Grep", "WebFetch", "WebSearch"].contains(name):
                return [name]
            default: return ["Bash(\(tool):*)"]
            }
        }
        denials += request.protectedPaths.flatMap { writeDenials(for: $0, tools: writers) }
        var seen: Set<String> = []
        return denials.filter { seen.insert($0).inserted }
    }

    private static func writeDenials(for path: String, tools: [String]) -> [String] {
        // Claude uses // for absolute paths and ./ for paths rooted in the working directory.
        let rooted = path.hasPrefix("//") || path.hasPrefix("./") || path.hasPrefix("~/") ? path
            : (path.hasPrefix("/") ? "/" : "./") + path
        let pattern = rooted.hasSuffix("/") ? rooted + "**" : rooted
        return tools.map { "\($0)(\(pattern))" }
    }
}
