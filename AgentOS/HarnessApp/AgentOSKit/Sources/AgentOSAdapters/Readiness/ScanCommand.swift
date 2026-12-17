import AgentOSCore
import Foundation

public enum ScanCommand {
    public static func run(arguments: [String], workingDirectory: URL, storageRoot: URL,
                           readSavedSettings: @Sendable () -> Data?) async throws -> (status: Int32, output: String) {
        var repoPath: String?
        var configPath: String?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--config" {
                index += 1
                guard configPath == nil, index < arguments.count, !arguments[index].hasPrefix("--") else {
                    return (1, "⛔️ Specify --config <file> once.\n")
                }
                configPath = arguments[index]
            } else {
                guard repoPath == nil, !argument.hasPrefix("--") else {
                    return (1, "⛔️ Unexpected scan argument: \(argument)\n")
                }
                repoPath = argument
            }
            index += 1
        }

        let directory = URL(filePath: workingDirectory.path, directoryHint: .isDirectory)
        let repo = repoPath.map {
            URL(filePath: $0, directoryHint: .isDirectory, relativeTo: directory).absoluteURL.standardizedFileURL
        } ?? directory
        let scanner = ReadinessScanner()
        let result: ScannedRepository
        switch await scanner.locate(repo) {
        case .blocked(let blocked):
            result = blocked
        case .repo(let location):
            if let configPath {
                let url = URL(filePath: configPath, directoryHint: .notDirectory, relativeTo: directory).absoluteURL
                let trial = TrialScanConfig(
                    file: url, contents: Result { try String(contentsOf: url, encoding: .utf8) },
                    baselineSuggestion: "Run `agentos baseline \(quote(repo.path)) --config \(quote(url.path))`.")
                let settings = readSavedSettings().flatMap { try? JSONDecoder().decode(HarnessSettings.self, from: $0) }
                result = await scanner.scan(location, harness: settings ?? HarnessSettings(), benchmark: false,
                                            trialConfig: trial, inspectWorkingCopy: false)
            } else {
                let ledger = try Ledger(store: RepositoryStorage.ledgerStore(for: location.identity, in: storageRoot))
                result = await scanner.scan(location, harness: HarnessSettings(), baseline: await ledger.workingState().baseline,
                                            benchmark: false, inspectWorkingCopy: false)
            }
        }
        return (result.scan.isReady ? 0 : 1, render(result, path: repo.path, isTrial: configPath != nil))
    }

    private static func render(_ result: ScannedRepository, path: String, isTrial: Bool) -> String {
        var lines = ["", "\u{001B}[1mReadiness scan of \(result.root?.path ?? path)\u{001B}[0m"]
        for finding in result.scan.findings {
            let icon = switch finding.severity {
            case .blocker: "⛔️"
            case .warning: "⚠️ "
            case .info: "ℹ️ "
            }
            lines.append("\(icon) \(finding.title)")
            if !finding.detail.isEmpty { lines.append("     \(finding.detail)") }
            if let suggestion = finding.suggestion { lines.append("     → \(suggestion)") }
        }
        if let draft = result.draft {
            lines += ["", "\u{001B}[1mDraft \(RepoConfig.path) (check it, then commit it)\u{001B}[0m", draft]
        }
        let conclusion = switch (isTrial, result.scan.isReady) {
        case (true, true): "Trial config has no blockers."
        case (false, true): "Ready for agents."
        case (_, false): "Not ready: fix the blockers first."
        }
        lines += ["", "\(result.scan.summary). \(conclusion)"]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
