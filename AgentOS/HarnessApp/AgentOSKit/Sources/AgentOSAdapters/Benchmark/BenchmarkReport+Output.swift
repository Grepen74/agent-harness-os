import Foundation

extension BenchmarkReport {
    public var markdown: String {
        var sections = ["# Benchmark report", "Harness build: \(Self.escape(harnessBuild.summary))"]
        if allowModified {
            sections.append("Run with `--allow-modified`.")
        }
        sections.append("## Overall\n\n\(Self.summaryTable(overall))")
        for category in categories {
            sections.append("## \(category.category.rawValue)\n\n\(Self.summaryTable(category.totals))")
        }
        for entry in entryRuns {
            let heading = "### \(Self.escape(entry.entryID)): \(Self.escape(entry.title)) (run \(entry.runNumber))"
            let metadata = Self.table(
                ["Entry", "Category", "Run", "Baseline", "Budget", "AI credits", "Over budget", "Wall time (s)", "Reason"],
                [[entry.entryID, entry.category.rawValue, String(entry.runNumber), entry.baselineResult,
                  String(entry.budget), String(entry.aiCredits), Self.yesNo(entry.overBudget), String(entry.wallTime),
                  entry.reason ?? ""]])
            let leaves = Self.table(
                ["Ticket", "Title", "Proven", "Completed unattended", "Stop reason", "Integration",
                 "AI credits", "Agent runs", "Landing attempts", "Configuration fingerprints"],
                entry.leaves.map { leaf in
                    [leaf.ticket, leaf.title, Self.yesNo(leaf.proven), Self.yesNo(leaf.completedUnattended),
                     leaf.stopReason, Self.yesNo(leaf.integration), String(leaf.aiCredits), String(leaf.agentRuns),
                     String(leaf.landingAttempts), leaf.configurationFingerprints.joined(separator: ", ")]
                })
            sections.append([heading, metadata, leaves].joined(separator: "\n\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    public func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(self)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try json.write(to: directory.appending(path: "report.json"), options: .atomic)
        try markdown.write(to: directory.appending(path: "report.md"), atomically: true, encoding: .utf8)
    }

    private static func summaryTable(_ totals: Totals) -> String {
        let share = totals.shareCompletedUnattended.map { String(format: "%.1f%%", $0 * 100) } ?? "N/A"
        return table(
            ["Leaves started", "Completed unattended", "Share completed unattended", "AI credits", "Agent runs"],
            [[String(totals.leavesStarted), String(totals.leavesCompletedUnattended), share,
              String(totals.aiCredits), String(totals.agentRuns)]])
    }

    private static func table(_ headings: [String], _ rows: [[String]]) -> String {
        ([headings, headings.map { _ in "---" }] + rows)
            .map { "| " + $0.map(escape).joined(separator: " | ") + " |" }
            .joined(separator: "\n")
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "|", with: "\\|")
            .components(separatedBy: .newlines).joined(separator: " ")
    }

    private static func yesNo(_ value: Bool) -> String { value ? "Yes" : "No" }
}
