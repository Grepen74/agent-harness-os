import AgentOSCore
import Foundation

/// Runs GitHub Copilot CLI non-interactively, one fresh session per job.
///
/// Tools: everything is allowed except the denied tools from the effective policy, passed as `--deny-tool`
/// patterns (deny rules win over `--allow-all-tools`). Protected paths are denied for file writes too; the
/// harness checks every branch for changes to them anyway, since a shell command can write any file.
///
/// Production: run agents in an isolated sandbox (container/VM) with minimal permissions, no secrets,
/// network limits and a budget; here it runs on your machine, restricted to the job's directory.
public struct CopilotCLI: Sendable {
    public var executable: String
    public var model: String?
    /// Tried in order when the CLI says `model` isn't available to the account (nil: the CLI's default model).
    public var fallbackModels: [String?]
    /// nil: the CLI's default. A model that doesn't support it runs with the CLI's default instead.
    public var effort: ReasoningEffort?
    public var timeout: Duration
    /// Policy names ("git push", "network installs") or Copilot patterns ("shell(rm)", "write(.env)").
    public var deniedTools: [String]
    public var protectedPaths: [String]
    /// Folders outside the job's directory the agent may read too (`--add-dir`), e.g. the harness's logs.
    public var extraDirectories: [URL] = []
    /// How long a run that shows its steps may stay quiet after the CLI said it's retrying a server error. Runs that
    /// recover go on within minutes; one that doesn't (the Mac slept, say) would otherwise wait for `timeout` and
    /// count as a failed attempt, so it ends as a workspace problem instead, tried again by itself. So does a run
    /// whose time runs out while it is still quiet after one.
    public var serverErrorStallLimit: Duration = .seconds(20 * 60)
    static let serverErrorMarker = "● Response was interrupted due to a server error"

    /// Where the CLI keeps its own settings, including your default model and effort (`$COPILOT_HOME`, else ~/.copilot).
    public var cliSettings = CopilotCLI.defaultSettingsFile()
    /// Environment used to read Copilot defaults and honor an explicit Copilot home for guarded runs.
    public var environment = ProcessInfo.processInfo.environment
    public var agentGuard: CopilotGuardConfiguration?
    var network: AgentNetworkAccess = .none
    /// Optional alternative hook attachment arguments, given the run's working directory.
    public var preToolUseLaunchArguments: (@Sendable (URL) -> [String])?

    public init(executable: String, model: String? = nil, fallbackModels: [String?] = [], effort: ReasoningEffort? = nil,
                timeout: Duration = .seconds(1200), deniedTools: [String] = HarnessSettings.deniedTools,
                protectedPaths: [String] = []) {
        self.executable = executable
        self.model = model
        self.fallbackModels = fallbackModels
        self.effort = effort
        self.timeout = timeout
        self.deniedTools = deniedTools
        self.protectedPaths = protectedPaths
    }

    public static func locate() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/copilot", "/usr/local/bin/copilot", "\(home)/.local/bin/copilot"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `silent`: only the agent's final response, for agents whose answer is parsed. Otherwise the output also
    /// shows each step as it happens, which is what you follow in the live log.
    public func arguments(prompt: String, in directory: URL, silent: Bool = true) -> [String] {
        arguments(prompt: prompt, in: directory, silent: silent, shellNetworkEnforced: false)
    }

    private func arguments(prompt: String, in directory: URL, silent: Bool, shellNetworkEnforced: Bool) -> [String] {
        var arguments = ["-p", prompt] + (silent ? ["-s"] : []) + ["--allow-all-tools", "--disable-builtin-mcps", "-C", directory.path]
        for extra in extraDirectories { arguments += ["--add-dir", extra.path] }
        for host in network.hostPatterns { arguments += ["--allow-url", host] }
        for pattern in Self.denyPatterns(tools: deniedTools, protectedPaths: protectedPaths,
                                         shellNetworkEnforced: shellNetworkEnforced) {
            arguments += ["--deny-tool", pattern]
        }
        if let model { arguments += ["--model", model] }
        if let effort { arguments += ["--reasoning-effort", effort.rawValue] }
        return arguments
    }

    static func defaultSettingsFile(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        func directory(_ key: String) -> URL? {
            environment[key].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
        }
        let home = directory("HOME") ?? FileManager.default.homeDirectoryForCurrentUser
        let copilotHome = directory("COPILOT_HOME") ?? home.appending(path: ".copilot", directoryHint: .isDirectory)
        return copilotHome.appending(path: "settings.json")
    }

    /// The model and effort a run starts with. What the harness doesn't choose is the CLI's default, which the
    /// harness can't know for sure (a repository default in a trusted folder overrides yours), so it names the
    /// defaults it can see as hints.
    public func runSettings() -> AgentRunSettings {
        let defaults = (try? Data(contentsOf: cliSettings))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func describe(_ chosen: String?, setting key: String, variable: String? = nil) -> String {
            if let chosen { return chosen }
            let hints = [variable.flatMap { name in environment[name].flatMap { $0.isEmpty ? nil : "\(name): \($0)" } },
                         (defaults[key] as? String).flatMap { $0.isEmpty ? nil : "your setting: \($0)" }].compactMap { $0 }
            return "the CLI's default" + (hints.isEmpty ? "" : " (\(hints.joined(separator: ", ")))")
        }
        return AgentRunSettings(model: describe(model, setting: "model", variable: "COPILOT_MODEL"),
                                effort: describe(effort?.rawValue, setting: "effortLevel"))
    }

    /// Copilot permission patterns for the policy's denied tools and protected paths.
    public static func denyPatterns(tools: [String], protectedPaths: [String]) -> [String] {
        denyPatterns(tools: tools, protectedPaths: protectedPaths, shellNetworkEnforced: false)
    }

    private static func denyPatterns(tools: [String], protectedPaths: [String], shellNetworkEnforced: Bool) -> [String] {
        var patterns: [String] = []
        for tool in tools {
            switch tool {
            case "network installs":
                patterns += AgentToolDenials.networkInstallCommands(shellNetworkEnforced: shellNetworkEnforced)
                    .map { "shell(\($0))" }
            case let pattern where pattern.contains("("):
                patterns.append(pattern)
            case "write", "shell":
                // Whole permission kinds: every file write, every shell command.
                patterns.append(tool)
            default:
                patterns.append("shell(\(tool))")
            }
        }
        // Copilot's write() matches trailing path components; folders and wildcards are left to the harness's check.
        patterns += protectedPaths.filter { !$0.hasSuffix("/") && !$0.contains("*") }.map { "write(\($0))" }
        var seen: Set<String> = []
        return patterns.filter { seen.insert($0).inserted }
    }

    func run(_ prompt: String, in directory: URL, log: URL? = nil, silent: Bool = true,
             agentContext: AgentContext = AgentContext(), includeComments: Bool = true,
             guardContext: CopilotGuardContext = .init(role: .implementer)) async throws -> String {
        try await runFallingBack(prompt, in: directory, log: log, silent: silent,
                                 agentContext: agentContext, includeComments: includeComments,
                                 guardContext: guardContext).output
    }

    struct Run: Sendable {
        let output: String
        /// The model that ran (nil: the CLI's default).
        let model: String?
        /// Models tried before it that the account can't use.
        let unavailableModels: [String]
        /// The model and effort it ran with; `fallback` says why when they aren't the ones it started with.
        let settings: AgentRunSettings
    }

    /// Runs with `model`, then each of `fallbackModels` in turn while the CLI says the model isn't available, and
    /// with the CLI's default effort when a model doesn't support `effort`. Every attempt shares one `timeout`.
    /// Settings it falls back to are reported to `AgentRunRecording.current`.
    func runFallingBack(_ prompt: String, in directory: URL, log: URL? = nil, silent: Bool = true,
                        agentContext: AgentContext = AgentContext(), includeComments: Bool = true,
                        guardContext: CopilotGuardContext = .init(role: .implementer)) async throws -> Run {
        var execution = CopilotExecution(deadline: ContinuousClock.now + timeout, now: { .now })
        return try await runFallingBack(prompt, in: directory, log: log, silent: silent, agentContext: agentContext,
                                        includeComments: includeComments, guardContext: guardContext, execution: &execution)
    }

    func runFallingBack(_ prompt: String, in directory: URL, log: URL?, silent: Bool,
                        agentContext: AgentContext = AgentContext(), includeComments: Bool = true,
                        guardContext: CopilotGuardContext, execution: inout CopilotExecution) async throws -> Run {
        let runID = guardContext.id ?? AgentRunRecording.current?.runID ?? UUID().uuidString
        var candidates: [String?] = []
        for candidate in [model] + fallbackModels where !candidates.contains(candidate) { candidates.append(candidate) }
        var unavailable: [String] = []
        var reasons: [String] = []
        for candidate in candidates {
            var attempt = self
            attempt.model = candidate
            var note = unavailable.isEmpty ? "" : "Model \(unavailable.map { "\"\($0)\"" }.joined(separator: ", ")) not "
                + "available; running with \(candidate.map { "\"\($0)\"" } ?? "the CLI's default model") instead.\n"
            while true {
                var settings = attempt.runSettings()
                if attempt.model != model || attempt.effort != effort {
                    settings.fallback = reasons.joined(separator: "; ")
                    if !execution.reportsThroughResult { AgentRunRecording.current?.record(fallback: settings) }
                }
                do {
                    let output = try await attempt.runOnce(prompt, in: directory, log: log, silent: silent, note: note,
                                                           settings: settings, agentContext: agentContext,
                                                           includeComments: includeComments, guardContext: guardContext,
                                                           runID: runID, execution: &execution)
                    return Run(output: output, model: candidate, unavailableModels: unavailable, settings: settings)
                } catch let failure as UnsupportedEffort where attempt.effort != nil {
                    note += "Reasoning effort \"\(failure.effort)\" isn't supported by this model; running with the "
                        + "CLI's default effort instead.\n"
                    reasons.append("\(candidate.map { "\"\($0)\"" } ?? "the CLI's default model") doesn't support "
                        + "reasoning effort \"\(failure.effort)\"")
                    attempt.effort = nil
                } catch let failure as UnavailableModel {
                    unavailable.append(failure.model)
                    reasons.append("model \"\(failure.model)\" isn't available")
                    break
                }
            }
        }
        let names = unavailable.map { "\"\($0)\"" }.joined(separator: ", ")
        throw AgentFailure("Model \(names) \(unavailable.count == 1 ? "isn't" : "aren't") available to your Copilot account. "
            + "Choose another one in Settings (Agent models, or Review → Reviewer and offered reviewer models) or in the repo config")
    }

    private struct UnavailableModel: Error { let model: String }
    private struct UnsupportedEffort: Error { let effort: String }

    private func runOnce(_ prompt: String, in directory: URL, log: URL?, silent: Bool, note: String,
                         settings: AgentRunSettings, agentContext: AgentContext, includeComments: Bool,
                         guardContext: CopilotGuardContext,
                         runID: RunID, execution: inout CopilotExecution) async throws -> String {
        _ = try timeRemaining(execution)
        let count = includeComments ? agentContext.ticketComments.count + (agentContext.parent?.comments.count ?? 0) : 0
        let guardUnavailable = guardUnavailable(version: execution.runtimeVersion ?? AgentRunRecording.current?.runtimeVersion)
        if let guardUnavailable { AgentRunRecording.current?.record(activity: guardUnavailable) }
        let guardNotice = guardUnavailable.map { "\($0)\n" } ?? ""
        let inventory = """
        \(guardNotice)\(note)Model: \(settings.model) · reasoning effort: \(settings.effort)
        Context inventory: comments: \(count)
        Linked issues: \(agentContext.linkedIssues.map(\.key).joined(separator: ", "))
        Parent: \(agentContext.parent?.key ?? "none")
        Design documents: \(agentContext.designDocumentPaths.joined(separator: ", "))

        """
        let canAttachHook = guardUnavailable == nil && agentGuard?.mode != .off
        let customArguments = canAttachHook ? preToolUseLaunchArguments?(directory) : nil
        let guarded = canAttachHook ? try configureGuard(guardContext, runID: runID, in: directory, log: log) : nil
        let log = guarded?.run.liveLog ?? log
        let logStart = log.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        let shellNetworkEnforced = customArguments == nil && guarded?.run.mode == .enforce
        let arguments = arguments(prompt: prompt, in: directory, silent: silent,
                                  shellNetworkEnforced: shellNetworkEnforced) + (customArguments ?? guarded?.arguments ?? [])
        let hookEnvironment = execution.environment ?? environment.filter { $0.key == "COPILOT_HOME" }
        let urlPermissions = try CopilotURLPermissions(environment: hookEnvironment)
        defer { urlPermissions.cleanUp(log: log) }
        let limit = try timeRemaining(execution)
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.run(executable, arguments, in: directory,
                                                 timeout: limit, log: log, timeZone: .current, environment: urlPermissions.environment,
                                                 logPreamble: inventory, appendToLog: guarded != nil || execution.runtimeVersion != nil,
                                                 stallWatch: silent ? nil : ProcessRunner.StallWatch(
                                                    marker: Self.serverErrorMarker, limit: serverErrorStallLimit),
                                                 onSpawn: {
                                                     AgentRunRecording.current?.record(network: network,
                                                         shellNetworkEnforced: shellNetworkEnforced)
                                                 })
        } catch {
            do { try recordGuardHits(guarded) }
            catch { AgentLog.append("Could not read agent guard hits: \(error)", to: log) }
            throw error
        }
        execution.model = model
        execution.effort = effort
        execution.settings = settings
        execution.output = result.output
        execution.timedOut = result.timedOut
        if let credits = Self.aiCredits(in: result.output) {
            execution.credits = (execution.credits ?? 0) + credits
            if !execution.reportsThroughResult {
                AgentRunRecording.current?.record(credits: credits)
            }
        }
        try recordGuardHits(guarded)
        if let log, let data = try? Data(contentsOf: log), data.count > logStart,
           let summary = Self.unattendedDenialSummary(String(decoding: data.dropFirst(logStart), as: UTF8.self)) {
            AgentLog.append(summary, to: log, producedAt: Date(), timeZone: .current)
        }
        guard result.status == 0 else {
            if let quiet = result.stalledFor {
                let minutes = quiet.components.seconds / 60
                throw WorkspaceProblem("copilot stopped responding after a server error (no output for "
                    + (minutes == 0 ? "under a minute" : minutes == 1 ? "1 minute" : "\(minutes) minutes") + (quiet < serverErrorStallLimit ? " when its time ran out)" : ")"))
            }
            if result.timedOut {
                throw AgentFailure("copilot timed out after \(timeout): \(result.output.suffix(300))", outOfTime: true)
            }
            if let unavailable = Self.unavailableModel(in: result.output, attempted: model) {
                throw UnavailableModel(model: unavailable)
            }
            if let effort = Self.unsupportedEffort(in: result.output) { throw UnsupportedEffort(effort: effort) }
            throw AgentFailure("copilot exited with \(result.status): \(result.output.suffix(300))")
        }
        return result.output
    }

    private func timeRemaining(_ execution: CopilotExecution) throws -> Duration {
        let limit = execution.now().duration(to: execution.deadline)
        guard limit > .zero else {
            throw AgentFailure("copilot timed out after \(timeout) (falling back took it all)", outOfTime: true)
        }
        return limit
    }

    /// Agents run unattended, so the CLI denies anything that would need a person's approval and the agent tries
    /// another way. Each denial costs a turn; the summary at the end of the agent log shows what to allow up front.
    static func unattendedDenialSummary(_ log: String) -> String? {
        let marker = "Denied, no one to approve "
        let denied = log.components(separatedBy: "\n").compactMap { line -> String? in
            guard let range = line.range(of: marker) else { return nil }
            return line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        }
        guard !denied.isEmpty else { return nil }
        var seen: Set<String> = []
        let unique = denied.filter { seen.insert($0).inserted }
        return "Harness: \(denied.count) request\(denied.count == 1 ? " was" : "s were") denied because no one can "
            + "approve them in an unattended run: \(unique.joined(separator: "; ")). Unattended agents can't ask, "
            + "so allow what they need up front (see \"Unattended permissions\" in docs/real-repo-mode.md)."
    }

    /// The model named in the CLI's `Model "…" is not available` error, if that's why it stopped. `No supported
    /// model available` names none; it comes, for example, from `--model auto` when Auto can't pick a model, so it
    /// counts against the `attempted` model (none when the run used the CLI's default).
    static func unavailableModel(in output: String, attempted: String? = nil) -> String? {
        guard let range = output.range(of: #"Model "([^"]+)" is not available"#, options: .regularExpression) else {
            return output.contains("No supported model available") ? attempted : nil
        }
        return output[range].split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
    }

    /// The effort named in the CLI's `Reasoning effort '…' is not supported` error, if that's why it stopped.
    static func unsupportedEffort(in output: String) -> String? {
        guard let range = output.range(of: #"Reasoning effort '([^']+)' is not supported"#, options: .regularExpression) else { return nil }
        return output[range].split(separator: "'", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
    }
}
