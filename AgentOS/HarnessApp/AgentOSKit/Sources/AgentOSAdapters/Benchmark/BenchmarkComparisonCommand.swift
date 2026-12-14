import AgentOSCore
import Foundation

public enum BenchmarkComparisonCommand {
    public static let usage = "usage: agentos bench compare <baseline report.json> <candidate report.json> [--out <file>]"

    public static func run(arguments: [String], workingDirectory: URL) -> BenchmarkCommandResult {
        guard arguments.count == 2 || arguments.count == 4,
              !arguments[0].isEmpty, !arguments[0].hasPrefix("-"),
              !arguments[1].isEmpty, !arguments[1].hasPrefix("-"),
              arguments.count == 2 || (arguments[2] == "--out" && !arguments[3].isEmpty && !arguments[3].hasPrefix("-")) else {
            return BenchmarkCommandResult(status: 2, output: usage)
        }
        do {
            let baseline = try readReport(arguments[0], in: workingDirectory)
            let candidate = try readReport(arguments[1], in: workingDirectory)
            let markdown = try baseline.markdown(comparedTo: candidate)
            if arguments.count == 4 {
                try write(markdown, to: BenchmarkCommand.fileURL(arguments[3], in: workingDirectory))
                return BenchmarkCommandResult(status: 0, output: "")
            }
            return BenchmarkCommandResult(status: 0, output: markdown)
        } catch {
            return BenchmarkCommandResult(status: 1, output: error.localizedDescription)
        }
    }

    public static func renderEntries(
        _ entries: [(label: String, baseline: [BenchmarkReport.EntryResult], candidate: [BenchmarkReport.EntryResult])]
    ) -> String {
        let rows = entries.map { entry -> (regressed: Bool, cells: [String]) in
            let baselineCount = entry.baseline.count
            let candidateCount = entry.candidate.count
            let baselineCompleted = completed(entry.baseline)
            let candidateCompleted = completed(entry.candidate)
            let baselineShare = baselineCompleted * candidateCount
            let candidateShare = candidateCompleted * baselineCount
            let comparable = baselineCount > 0 && candidateCount > 0
            let regressed = comparable && candidateShare < baselineShare
            let outcome = !comparable ? "N/A" : regressed ? "Lost" : candidateShare > baselineShare ? "Won" : "Tied"
            return (regressed, [entry.label, share(baselineCompleted, of: baselineCount),
                                share(candidateCompleted, of: candidateCount), outcome])
        }
        let columns = ["Entry", "Baseline", "Candidate", "Candidate outcome"]
        let regressions = rows.filter(\.regressed).map(\.cells)
        let others = rows.filter { !$0.regressed }.map(\.cells)
        var sections = ["Share of runs completed unattended:", "## Regressions",
                        regressions.isEmpty ? "No entry regressed." : BenchmarkReport.table(columns, regressions)]
        if !others.isEmpty {
            sections += ["## Other entries", BenchmarkReport.table(columns, others)]
        }
        return sections.joined(separator: "\n\n")
    }

    private static func completed(_ runs: [BenchmarkReport.EntryResult]) -> Int {
        runs.count { $0.baselinePassed == true && $0.leaves.allSatisfy(\.completedUnattended) }
    }

    private static func share(_ completed: Int, of total: Int) -> String {
        guard total > 0 else { return "No runs" }
        let percentage = String(format: "%.1f%%", 100 * Double(completed) / Double(total))
        return "\(completed)/\(total) (\(percentage))"
    }

    private static func readReport(_ path: String, in directory: URL) throws -> ComparisonReport {
        let url = BenchmarkCommand.fileURL(path, in: directory)
        let report: BenchmarkReport
        do {
            report = try JSONDecoder().decode(BenchmarkReport.self, from: Data(contentsOf: url))
        } catch {
            throw BenchmarkInputError("Could not read benchmark report '\(url.path)': \(error.localizedDescription)")
        }
        guard let identity = report.setIdentity else {
            throw BenchmarkInputError("Benchmark report '\(url.path)' has no set identity. Replay the set with a newer agentos.")
        }
        return ComparisonReport(identity: identity, runs: report.entryRuns,
                                configurationParts: report.configurationParts, path: url.path)
    }

    private static func write(_ markdown: String, to url: URL) throws {
        do {
            try Data(markdown.utf8).write(to: url, options: .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            throw BenchmarkInputError("Output file '\(url.path)' already exists. Choose a new --out file.")
        } catch {
            throw BenchmarkInputError("Could not write comparison to '\(url.path)': \(error.localizedDescription)")
        }
    }
}

private struct ComparisonReport {
    let identity: BenchmarkReport.SetIdentity
    let runs: [BenchmarkReport.EntryResult]
    let configurationParts: [String: RunConfigurationParts]?
    let path: String

    func markdown(comparedTo candidate: Self) throws -> String {
        guard identity.name == candidate.identity.name else {
            throw BenchmarkInputError("Set names differ: baseline '\(identity.name)', candidate '\(candidate.identity.name)'.")
        }
        guard identity.entries.count == candidate.identity.entries.count else {
            throw BenchmarkInputError("Set '\(identity.name)' has different numbers of entries: "
                                      + "baseline \(identity.entries.count), candidate \(candidate.identity.entries.count).")
        }

        let pairs = zip(identity.entries, candidate.identity.entries).enumerated()
        for (index, (before, after)) in pairs {
            let field: String
            if before.commit != after.commit { field = "pinned commit" }
            else if before.ticket.title != after.ticket.title { field = "ticket title" }
            else if before.ticket.description != after.ticket.description { field = "ticket description" }
            else if before.ticket.acceptanceCriteria != after.ticket.acceptanceCriteria { field = "ticket acceptance criteria" }
            else { continue }
            throw BenchmarkInputError("\(before.label(at: index)): \(field) differs.")
        }

        let baselineRuns = try runsByEntry()
        let candidateRuns = try candidate.runsByEntry()
        let entries = try identity.entries.enumerated().map { index, entry in
            let before = baselineRuns[index]
            let after = candidateRuns[index]
            let label = entry.label(at: index)
            guard before.count == after.count else {
                throw BenchmarkInputError("\(label): different numbers of runs: baseline \(before.count), candidate \(after.count).")
            }
            guard !before.isEmpty else { throw BenchmarkInputError("\(label): neither report records any runs.") }
            return (label: entry.id.map { "\($0): \(entry.ticket.title)" } ?? label, baseline: before, candidate: after)
        }
        let sections = ["# Benchmark comparison: \(BenchmarkReport.escape(identity.name))",
                        BenchmarkComparisonCommand.renderEntries(entries),
                        "## Configuration differences",
                        try BenchmarkConfigurationComparison.markdown(baseline: configurationParts,
                                                                      candidate: candidate.configurationParts)]
        return sections.joined(separator: "\n\n") + "\n"
    }

    private enum RunEntryKey: Hashable {
        case position(Int)
        case id(String)
    }

    private func runsByEntry() throws -> [[BenchmarkReport.EntryResult]] {
        var groups = Dictionary(grouping: runs) { run in
            run.setEntry.map { RunEntryKey.position($0.position) } ?? .id(run.entryID)
        }
        let result = try identity.entries.enumerated().map { index, entry in
            let position = index + 1
            let rows = groups.removeValue(forKey: .position(position))
                ?? groups.removeValue(forKey: .id(entry.id ?? "entry-\(position)")) ?? []
            guard Set(rows.map(\.runNumber)).count == rows.count else {
                throw BenchmarkInputError("\(entry.label(at: index)): duplicate runs in report '\(path)'.")
            }
            return rows
        }
        guard groups.isEmpty else {
            throw BenchmarkInputError("Benchmark report '\(path)' has runs that do not match its set identity.")
        }
        return result
    }
}

private extension BenchmarkReport.SetIdentity.Entry {
    func label(at index: Int) -> String {
        BenchmarkSet.entryLabel(index: index, id: id, title: ticket.title)
    }
}
