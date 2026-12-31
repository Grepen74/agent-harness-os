import AgentOSCore
import Foundation

/// Really builds and tests the package with SwiftPM.
/// Production: the repo's CI pipeline, with lint, static analysis, coverage, HIL/SIL… per policy profile,
/// and only the tests affected by the change (doc 08 §6).
public struct SwiftPMCheckRunner: CheckRunner {
    private let runCommand: @Sendable (String, [String], URL, Duration, URL?) async throws -> ProcessRunner.Result

    public init(swiftExecutable: String = "swift", policy: EffectivePolicy? = nil) {
        let allowlist = policy?.checkEnvironment ?? .standard
        runCommand = { executable, arguments, directory, timeout, log in
            let explicitPath = swiftExecutable.hasPrefix("/")
            return try await ProcessRunner.run(explicitPath ? swiftExecutable : executable,
                                               explicitPath ? Array(arguments.dropFirst()) : [swiftExecutable] + arguments.dropFirst(),
                                               in: directory, timeout: timeout, log: log, appendToLog: true,
                                               environmentPolicy: .checks(allowlist))
        }
    }

    public init(runCommand: @escaping @Sendable (String, [String], URL) async throws -> ProcessRunner.Result) {
        self.runCommand = { executable, arguments, directory, _, log in
            let result = try await runCommand(executable, arguments, directory)
            if !result.output.isEmpty { AgentLog.append(result.output, to: log) }
            return result
        }
    }

    public func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
        await runChecks(in: directory, only: testTarget, log: nil)
    }

    public func toolVersions(in directory: URL, log: URL?) async -> [String: String] {
        do {
            let result = try await runCommand("/usr/bin/env", ["swift", "--version"], directory, .seconds(30), nil)
            if result.status == 0, let first = result.output.split(whereSeparator: \.isNewline).first {
                return ["swift": String(first)]
            }
            AgentLog.append("Could not identify the Swift version (status \(result.status)): \(result.output)", to: log)
        } catch {
            AgentLog.append("Could not identify the Swift version: \(error)", to: log)
        }
        return ["swift": "unknown"]
    }

    public func runChecks(in directory: URL, only testTarget: String?, log: URL?) async -> CheckOutput {
        let filter = testTarget.map { ["--filter", SwiftTestSuiteSelector.pattern(for: $0)] } ?? []
        do {
            let result = try await runCommand("/usr/bin/env", ["swift", "test"] + filter, directory, .seconds(1200), log)
            let passed = result.status == 0
            return CheckOutput(passed: passed, summary: passed ? "swift test passed" : Self.summarize(result.output),
                               log: result.output, failingTargets: passed ? [] : Self.failingTargets(in: result.output),
                               failureKind: result.crashSignal.map { .runnerCrash(signal: $0) } ?? .reportedFailure,
                               failureLocations: passed ? [] : Self.failureLocations(in: result.output, checkout: directory))
        } catch {
            AgentLog.append("Could not run swift test: \(error)", to: log)
            return CheckOutput(passed: false, summary: "could not run swift test: \(error)", log: "\(error)")
        }
    }

    /// Picks the first meaningful error line so the same failure gives the same summary. Skips Swift Testing's
    /// progress lines ("◇ … started", "✔ … passed", "↳ …"): they quote test arguments, which may contain "error:".
    static func summarize(_ log: String) -> String {
        let lines = log.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !["◇", "✔", "↳"].contains { line.hasPrefix($0) } }
        let interesting = lines.first { $0.contains("error:") }
            ?? lines.first { $0.contains("Expectation failed") || $0.contains("recorded an issue") }
            ?? lines.last ?? "swift test failed"
        // Strip absolute paths so the summary is stable between runs.
        return String(interesting.split(separator: "/").last ?? Substring(interesting)).prefix(200).description
    }

    /// Each node's tests live in `Tests/<Target>/<Target>.swift`, so failures name their target either by
    /// folder (compile errors) or by file name (test issues).
    static func failingTargets(in log: String) -> Set<String> {
        var targets: Set<String> = []
        for line in log.split(separator: "\n") where line.contains("error") || line.contains("recorded an issue") {
            for match in line.matches(of: /Tests\/(\w+Tests)\/|(\w+Tests)\.swift:\d+/) {
                if let name = match.output.1 ?? match.output.2 { targets.insert(String(name)) }
            }
        }
        return targets
    }
}
