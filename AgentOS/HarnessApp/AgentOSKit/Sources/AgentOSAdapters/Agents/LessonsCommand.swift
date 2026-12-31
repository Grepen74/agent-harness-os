import AgentOSCore
import Foundation

public enum LessonsCommand {
    public static let usage = "usage: agentos lessons [<repo path>] [--since <date>] [--known <file>] --out <file>"

    public static func run(arguments: [String], workingDirectory: URL, storageRoot: URL,
                           locateCopilot: @escaping @Sendable () -> String? = { CopilotCLI.locate() }) async
        -> (status: Int32, output: String) {
        await run(arguments: arguments, workingDirectory: workingDirectory, storageRoot: storageRoot,
                  runtime: CopilotLessonRuntime(locate: locateCopilot),
                  agentEnvironmentAllowlist: EnvironmentAllowlist.standard
                    .includingSettings(CopilotRuntime.environmentSettings).allowedEntries)
    }

    public static func run(
        arguments: [String], workingDirectory: URL, storageRoot: URL, runtime: any AgentRuntime,
        decodeSuggestions: (@Sendable (_ output: String, _ groupKeys: [String]) async
            -> [String: (rule: String, placement: String)])? = nil
    ) async -> (status: Int32, output: String) {
        await run(arguments: arguments, workingDirectory: workingDirectory, storageRoot: storageRoot,
                  runtime: runtime, agentEnvironmentAllowlist: nil, decodeSuggestions: decodeSuggestions)
    }

    private static func run(
        arguments: [String], workingDirectory: URL, storageRoot: URL, runtime: any AgentRuntime,
        agentEnvironmentAllowlist: [String]?,
        decodeSuggestions: (@Sendable (_ output: String, _ groupKeys: [String]) async
            -> [String: (rule: String, placement: String)])? = nil
    ) async -> (status: Int32, output: String) {
        do {
            let options = try Options(arguments, in: workingDirectory)
            let location: RepositoryLocation
            switch await ReadinessScanner().locate(options.repo) {
            case .repo(let found): location = found
            case .blocked(let blocked):
                return (1, "Cannot locate the repository at \(options.repo.path): \(blocked.scan.summary)\n")
            }

            let store = RepositoryStorage.ledgerStore(for: location.identity, in: storageRoot)
            let report = options.out.resolvingSymlinksInPath()
            guard !contains(report, in: storageRoot), report.path != store.fileURL.resolvingSymlinksInPath().path,
                  !options.out.pathComponents.contains(where: { $0.lowercased() == ".git" }),
                  !report.pathComponents.contains(where: { $0.lowercased() == ".git" }) else {
                throw UsageError("--out must be outside Git metadata and harness storage.")
            }

            // Read the store directly so a repo with no ledger needs no storage setup.
            let records = try store.loadAll()
            let intact = Ledger.intactPrefixCount(of: records)
            guard intact == records.count else {
                throw LedgerError.unreadable("chain broken at record \(intact)")
            }
            let groups = LessonFinder.groups(in: records.map(\.event), since: options.since,
                                             known: options.known, calendar: calendar)
            let evidence = LessonFinder.evidence(for: groups, in: records)
            var suggestions: [String: (rule: String, placement: String)] = [:]
            var failure: String?
            if !groups.isEmpty {
                do {
                    let lock = try RepositoryStorage.lock(for: location.identity, in: storageRoot)
                    defer { lock.release() }
                    let ledger = try Ledger(store: store)
                    _ = try await ledger.recoverAuxiliaryAgentRuns()
                    suggestions = try await suggest(evidence, runtime: runtime, repo: location.root,
                                                    storageRoot: storageRoot, ledger: ledger,
                                                    artifacts: FileArtifactStore(directory: store.fileURL
                                                        .deletingLastPathComponent().appending(path: "artifacts")),
                                                    agentEnvironmentAllowlist: agentEnvironmentAllowlist,
                                                    decode: decodeSuggestions)
                } catch {
                    failure = String(describing: error)
                }
            }

            let markdown = render(groups: groups, evidence: evidence, suggestions: suggestions, failure: failure)
            try Data(markdown.utf8).write(to: options.out, options: .atomic)
            let written = "Wrote lessons report to \(options.out.path)."
            if let failure { return (1, "\(written) The agent run failed: \(failure)\n") }
            return (0, "\(written)\n")
        } catch let error as UsageError {
            return (1, "\(error.message)\n\(usage)\n")
        } catch {
            return (1, "Could not write the lessons report: \(error)\n")
        }
    }

    private static func suggest(
        _ groups: [LessonGroupEvidence], runtime: any AgentRuntime, repo: URL, storageRoot: URL,
        ledger: Ledger, artifacts: any ArtifactStore, agentEnvironmentAllowlist: [String]?,
        decode: (@Sendable (String, [String]) async -> [String: (rule: String, placement: String)])?
    ) async throws -> [String: (rule: String, placement: String)] {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "agentos-lessons-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard !contains(scratch, in: repo), !contains(scratch, in: storageRoot) else {
            throw AgentFailure("The temporary directory must be outside the checkout and harness storage.")
        }
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let configuration = AgentRuntimeConfiguration(
            model: nil, effort: nil, fallbackModels: [], fallbackEfforts: [], extraReadableDirectories: [],
            deniedTools: [], protectedPaths: [], guardMode: .enforce, timeout: .seconds(1200))
        let writer = RuntimeLessonWriter(runtime: runtime, configuration: configuration)
        let result: Result<[String: (rule: String, placement: String)], any Error>
        do {
            let workspace = scratch.appending(path: "workspace", directoryHint: .isDirectory)
            try files.createDirectory(at: workspace, withIntermediateDirectories: false)
            let parts = RunConfigurationParts(
                harnessBuild: HarnessBuildStamp.current, effectivePolicyJSON: #"{"agentGuard":"enforce"}"#,
                role: .diagnoser, model: "default", effort: "default", agentRuntimeName: runtime.name,
                agentRuntimeVersion: runtime.version(in: workspace) ?? "unknown", pipelineVariant: "lessons",
                agentEnvironmentAllowlist: agentEnvironmentAllowlist)
            result = .success(try await Reconciler.runLessonWriter(
                in: workspace, ledger: ledger, runner: LocalRunner(id: "local"), artifacts: artifacts,
                configuration: parts
            ) { log in
                if let decode {
                    let keys = groups.map(\.key)
                    let output = try await writer.suggestionOutput(for: groups, in: workspace, log: log)
                    let decoded = await decode(output, keys)
                    guard Set(decoded.keys) == Set(keys), decoded.values.allSatisfy({
                        !$0.rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && !$0.placement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }) else {
                        throw AgentFailure("The agent did not return usable suggestions.")
                    }
                    return decoded
                }
                return try await writer.suggestRules(for: groups, in: workspace, log: log).mapValues {
                    (rule: $0.rule, placement: placementLabel($0.placement))
                }
            })
        } catch {
            result = .failure(error)
        }
        try files.removeItem(at: scratch)
        return try result.get()
    }

    private static func placementLabel(_ placement: LessonPlacement) -> String {
        switch placement {
        case .agentsMD: "AGENTS.md"
        case .rolePrompt: "Role prompt"
        case .readinessScanCheck: "Readiness scan check"
        case .preflightCheck: "Preflight check"
        }
    }

    private static func render(groups: [LessonGroup], evidence: [LessonGroupEvidence],
                               suggestions: [String: (rule: String, placement: String)], failure: String?) -> String {
        var lines = ["# Lessons from the ledger", ""]
        if groups.isEmpty { lines += ["No recurring problems were found.", ""] }
        for (group, evidence) in zip(groups, evidence) {
            lines += ["## \(group.key)", "", "- **Subject:** \(group.subject)", "- **Count:** \(group.count)",
                      "- **Tickets:** \(group.tickets.joined(separator: ", "))",
                      "- **Confidence:** \(group.confidence.rawValue)", "", "Examples:"]
            lines += evidence.examples.map { example in
                let text = example.text.components(separatedBy: .newlines).joined(separator: " ")
                return "- Ledger #\(example.ledgerPosition): \(text)"
            }
            lines.append("")
            if let failure {
                lines.append("**Suggested rule:** No suggestion: the agent run failed (\(failure)). Run agentos lessons again.")
            } else if let suggestion = suggestions[group.key] {
                lines += ["**Suggested rule:** \(suggestion.rule)", "", "**Placement:** \(suggestion.placement)"]
            }
            lines.append("")
        }
        lines += ["To adopt a lesson, open a pull request with the rule. Include a benchmark comparison "
                  + "if it changes a role prompt or the pipeline.", ""]
        return lines.joined(separator: "\n")
    }

    private static func contains(_ file: URL, in directory: URL) -> Bool {
        let root = directory.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
        return file.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }.starts(with: root)
    }

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private struct UsageError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private struct Options {
        let repo: URL
        let out: URL
        let since: Date?
        let known: [KnownLesson]

        init(_ arguments: [String], in workingDirectory: URL) throws {
            var repoPath: String?
            var values: [String: String] = [:]
            var args = arguments.makeIterator()
            while let arg = args.next() {
                switch arg {
                case "--since", "--known", "--out":
                    guard values[arg] == nil, let value = args.next(), !value.isEmpty, !value.hasPrefix("--") else {
                        throw UsageError("Specify \(arg) with a value, at most once.")
                    }
                    values[arg] = value
                default:
                    guard repoPath == nil, !arg.hasPrefix("--"), !arg.isEmpty else {
                        throw UsageError("Unexpected lessons argument: \(arg)")
                    }
                    repoPath = arg
                }
            }
            guard let outPath = values["--out"] else { throw UsageError("Specify --out <file>.") }
            let directory = URL(filePath: workingDirectory.path, directoryHint: .isDirectory)
            func resolve(_ path: String, as hint: URL.DirectoryHint) -> URL {
                URL(filePath: path, directoryHint: hint, relativeTo: directory).absoluteURL.standardizedFileURL
            }
            repo = repoPath.map { resolve($0, as: .isDirectory) } ?? directory
            out = resolve(outPath, as: .notDirectory)
            if let day = values["--since"] {
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.calendar = calendar
                format.timeZone = calendar.timeZone
                format.dateFormat = "yyyy-MM-dd"
                guard let date = format.date(from: day), format.string(from: date) == day else {
                    throw UsageError("--since must be a valid date in YYYY-MM-DD format.")
                }
                since = date
            } else {
                since = nil
            }
            if let path = values["--known"] {
                let file = resolve(path, as: .notDirectory)
                do {
                    known = try Hashing.decoder().decode([KnownLesson].self, from: Data(contentsOf: file))
                } catch {
                    throw UsageError("Cannot read --known \(path): \(error)")
                }
                guard file.resolvingSymlinksInPath().path != out.resolvingSymlinksInPath().path else {
                    throw UsageError("--out must not replace the --known file.")
                }
            } else {
                known = []
            }
        }
    }
}

private struct CopilotLessonRuntime: AgentRuntime {
    let locate: @Sendable () -> String?

    func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
        guard let executable = locate() else {
            throw AgentFailure("Copilot CLI was not found")
        }
        let scratch = request.workingDirectory.deletingLastPathComponent()
        guard let config = CopilotGuardConfiguration.forHarness(mode: .enforce, storage: scratch) else {
            throw AgentFailure("The Copilot guard could not be configured")
        }
        let home = scratch.appending(path: "copilot", directoryHint: .isDirectory)
        let runtime = CopilotRuntime(executable: executable, environment: ["COPILOT_HOME": home.path],
                                     guardStorage: scratch, guardCommand: config.command, now: { .now })
        return try await runtime.run(request)
    }
}
