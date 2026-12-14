// Expected API: agentos bench compare <baseline report.json> <candidate report.json> [--out <file>].
// Reports keep their existing entryRuns and add optional setIdentity {name, entries: [{id?, commit, ticket}]},
// where ticket has the benchmark set's title, description and acceptanceCriteria. Older reports omit it.
// Criterion 5 (README and Running benchmarks Help documentation) is checked in the implementation diff.
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_221Tests {
    @Test func printsMarkdownOrWritesTheSameComparisonToTheRequestedFile() async throws {
        let files = try Fixtures()
        defer { files.remove() }
        try files.writePair()

        let printed = try await files.compare()
        try #require(printed.status == 0, "\(printed.diagnostic)")
        Self.expectOutcome("Search behavior", id: "search", baseline: 100, candidate: 100, outcome: "tied",
                           in: printed.stdout)

        let output = "paired comparison.md"
        let written = try await files.compare("--out", output)
        try #require(written.status == 0, "\(written.diagnostic)")
        let url = files.directory.appending(path: output)
        try #require(FileManager.default.fileExists(atPath: url.path), "--out did not create \(output)")
        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved.trimmingCharacters(in: .newlines) == printed.stdout.trimmingCharacters(in: .newlines))
        #expect(!written.stdout.contains(printed.stdout.trimmingCharacters(in: .newlines)))
    }

    @Test func refusesAnExistingOutputFileWithoutOverwritingIt() async throws {
        let files = try Fixtures()
        defer { files.remove() }
        try files.writePair()
        let output = "my existing comparison.md"
        let url = files.directory.appending(path: output)
        let original = Data("Notes from an earlier comparison.\n".utf8)
        try original.write(to: url)

        let result = try await files.compare("--out", output)
        #expect(result.status != 0)
        #expect(result.diagnostic.contains(output))
        #expect(try Data(contentsOf: url) == original)
    }

    @Test(arguments: Difference.allCases)
    func refusesDifferentSetsAndIdentifiesWhatDiffers(_ difference: Difference) async throws {
        let files = try Fixtures()
        defer { files.remove() }
        let first = Entry(id: "search", title: "Search behavior")
        let second = Entry(id: nil, title: "Keyboard shortcuts")
        try files.write("baseline report.json", entries: [first, second])
        var changed = first
        switch difference {
        case .setName:
            try files.write("candidate report.json", setName: "Different set", entries: [first, second])
        case .entryCount:
            try files.write("candidate report.json", entries: [first])
        case .namedCommit:
            changed.commit = String(repeating: "b", count: 40)
            try files.write("candidate report.json", entries: [changed, second])
        case .unnamedCommit:
            var unnamed = second
            unnamed.commit = String(repeating: "c", count: 40)
            try files.write("candidate report.json", entries: [first, unnamed])
        case .ticketTitle:
            changed.title = "Renamed search behavior"
            try files.write("candidate report.json", entries: [changed, second])
        case .ticketDescription:
            changed.description = "Replay a changed description."
            try files.write("candidate report.json", entries: [changed, second])
        case .ticketCriterion:
            changed.criteria = ["Prove the changed criterion."]
            try files.write("candidate report.json", entries: [changed, second])
        }

        let result = try await files.compare()
        try #require(result.status == 1, "\(result.diagnostic)")
        switch difference {
        case .setName:
            #expect(result.diagnostic.contains("Replay set"))
            #expect(result.diagnostic.contains("Different set"))
        case .entryCount:
            #expect(result.diagnostic.contains("Replay set") || result.diagnostic.contains("Entry 2 ('Keyboard shortcuts')"))
            #expect(Self.matches(#"\b(?:entries|entry count|entry counts|number of entries)\b"#, in: result.diagnostic))
        case .unnamedCommit:
            #expect(result.diagnostic.contains("Entry 2 ('Keyboard shortcuts')"))
            #expect(Self.matches(#"\bcommit\b"#, in: result.diagnostic))
        case .namedCommit:
            #expect(result.diagnostic.contains("Entry 'search'") || result.diagnostic.contains("Entry 1 ('Search behavior')"))
            #expect(Self.matches(#"\bcommit\b"#, in: result.diagnostic))
        case .ticketTitle, .ticketDescription, .ticketCriterion:
            #expect(result.diagnostic.contains("Entry 'search'") || result.diagnostic.contains("Entry 1 ('Search behavior')"))
            #expect(Self.matches(#"\bticket\b"#, in: result.diagnostic))
        }
    }

    @Test(arguments: [true, false])
    func rejectsAnOlderReportAndNamesTheFileThatLacksIdentity(legacyBaseline: Bool) async throws {
        let files = try Fixtures()
        defer { files.remove() }
        try files.write("baseline report.json", recordsIdentity: !legacyBaseline)
        try files.write("candidate report.json", recordsIdentity: legacyBaseline)

        let result = try await files.compare()
        try #require(result.status == 1, "\(result.diagnostic)")
        #expect(result.diagnostic.contains(legacyBaseline ? "baseline report.json" : "candidate report.json"))
        #expect(Self.matches(#"\b(?:set|identity|older|old|legacy)\b"#, in: result.diagnostic))
    }

    @Test func refusesUnequalRunsPerEntryAndNamesBothRunCounts() async throws {
        let files = try Fixtures()
        defer { files.remove() }
        let entries = [Entry(id: "search", title: "Search behavior"), Entry(id: "keys", title: "Keyboard shortcuts")]
        try files.write("baseline report.json", entries: entries, outcomes: Array(repeating: [.completed, .partial], count: 2))
        try files.write("candidate report.json", entries: entries,
                        outcomes: Array(repeating: [.completed, .partial, .completed, .partial], count: 2))

        let result = try await files.compare()
        try #require(result.status == 1, "\(result.diagnostic)")
        #expect(Self.matches(#"\bruns?\b"#, in: result.diagnostic))
        #expect(Self.matches(#"\b2\b"#, in: result.diagnostic))
        #expect(Self.matches(#"\b4\b"#, in: result.diagnostic))
    }

    @Test func comparesSharesOfRunsWithPassingBaselinesAndEveryLeafCompletedUnattended() async throws {
        let files = try Fixtures()
        defer { files.remove() }
        let entries = [
            Entry(id: "search", title: "Search behavior"),
            Entry(id: "keys", title: "Keyboard shortcuts"),
            Entry(id: "nav", title: "Navigation behavior"),
        ]
        try files.write("baseline report.json", entries: entries, outcomes: [
            [.completed, .failedBaseline, .partial, .partial],
            [.completed, .completed, .completed, .partial],
            [.completed, .completed, .partial, .failedBaseline],
        ])
        try files.write("candidate report.json", entries: entries, outcomes: [
            [.completed, .completed, .completed, .partial],
            [.completed, .partial, .failedBaseline, .setupFailed],
            [.partial, .completed, .setupFailed, .completed],
        ], reverseRunRows: true)

        let result = try await files.compare()
        try #require(result.status == 0, "\(result.diagnostic)")
        Self.expectOutcome("Search behavior", id: "search", baseline: 25, candidate: 75, outcome: "won",
                           in: result.stdout)
        Self.expectOutcome("Keyboard shortcuts", id: "keys", baseline: 75, candidate: 25, outcome: "lost",
                           in: result.stdout)
        Self.expectOutcome("Navigation behavior", id: "nav", baseline: 50, candidate: 50, outcome: "tied",
                           in: result.stdout)
    }

    enum Difference: CaseIterable, Sendable {
        case setName, entryCount, namedCommit, unnamedCommit, ticketTitle, ticketDescription, ticketCriterion
    }

    private static func expectOutcome(_ title: String, id: String, baseline: Int, candidate: Int,
                                      outcome: String, in markdown: String,
                                      sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        let lines = markdownRows(markdown)
        for (index, columns) in lines.enumerated() {
            guard let baselineColumn = columns.firstIndex(where: { matches(#"\bbaseline\b"#, in: $0) }),
                  let candidateColumn = columns.firstIndex(where: { matches(#"\bcandidate\b"#, in: $0) }),
                  lines.indices.contains(index + 1), lines[index + 1].count == columns.count,
                  lines[index + 1].allSatisfy({ matches("^:?-+:?$", in: $0) }) else { continue }
            let rows = lines.dropFirst(index + 2).prefix { $0.count == columns.count }
            guard let row = rows.first(where: { cells in
                cells.contains { $0.contains(title) || $0.trimmingCharacters(in: CharacterSet(charactersIn: "`*")) == id }
            }) else { continue }
            #expect(Self.showsShare(baseline, in: row[baselineColumn]), "Baseline: \(row)", sourceLocation: sourceLocation)
            #expect(Self.showsShare(candidate, in: row[candidateColumn]), "Candidate: \(row)", sourceLocation: sourceLocation)
            #expect(Self.matches("\\b\(outcome)\\b", in: row.joined(separator: " ")), "\(title): \(row)",
                    sourceLocation: sourceLocation)
            return
        }
        Issue.record("Missing \(title) in a comparison table with baseline and candidate columns:\n\(markdown)",
                     sourceLocation: sourceLocation)
    }

    private static func markdownRows(_ markdown: String) -> [[String]] {
        markdown.components(separatedBy: .newlines).map { line in
            var content = line.trimmingCharacters(in: .whitespaces)
            guard content.contains("|") else { return [] }
            if content.hasPrefix("|") { content.removeFirst() }
            if content.hasSuffix("|") { content.removeLast() }
            return content.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    private static func showsShare(_ percentage: Int, in text: String) -> Bool {
        if matches("(?<![\\d.])\(percentage)(?:\\.0+)?\\s*%", in: text) { return true }
        // A fraction also expresses the share (for example 2/4 or 1 of 2).
        guard let range = text.range(of: #"\b\d+\s*(?:/|of)\s*\d+\b"#, options: .regularExpression) else { return false }
        let counts = text[range].split { !$0.isNumber }.compactMap { Int($0) }
        return counts.count == 2 && counts[1] > 0 && Double(counts[0]) / Double(counts[1]) == Double(percentage) / 100
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.caseInsensitive, .regularExpression]) != nil
    }
}

private struct Entry {
    let id: String?
    var title: String
    var commit = String(repeating: "a", count: 40)
    var description = "Replay this benchmark ticket."
    var criteria = ["Prove the benchmark ticket."]

    var identity: [String: Any] {
        var fields: [String: Any] = [
            "commit": commit,
            "ticket": ["title": title, "description": description, "acceptanceCriteria": criteria],
        ]
        if let id { fields["id"] = id }
        return fields
    }
}

private enum Outcome {
    case completed, partial, failedBaseline, setupFailed

    func leaves(entryID: String, number: Int) -> [[String: Any]] {
        switch self {
        case .completed, .partial:
            return (1...2).map { index in
                let unattended = self == .completed || index == 1
                let leafID = "\(entryID)-\(number)-\(index)"
                return [
                    "nodeID": leafID, "ticket": "LOCAL-\(index)", "title": "Leaf \(index)",
                    "proven": true, "completedUnattended": unattended, "stopReason": "Done",
                    "integration": false, "costs": [String: Double](), "agentRuns": 1, "landingAttempts": 1,
                    "configurationFingerprints": [String](),
                ]
            }
        case .failedBaseline, .setupFailed:
            return []
        }
    }

    var baselineResult: String {
        switch self {
        case .completed, .partial: "passed"
        case .failedBaseline: "baseline fails"
        case .setupFailed: "Could not set up benchmark repository"
        }
    }

    var baselinePassed: Bool? {
        switch self {
        case .completed, .partial: true
        case .failedBaseline: false
        case .setupFailed: nil
        }
    }
}

private struct Fixtures {
    let directory: URL

    init() throws {
        let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH221_SCRATCH"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        directory = scratch.appending(path: "GH-221-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func writePair() throws {
        try write("baseline report.json")
        try write("candidate report.json")
    }

    func write(_ filename: String, setName: String = "Replay set",
               entries: [Entry] = [Entry(id: "search", title: "Search behavior")],
               outcomes: [[Outcome]]? = nil, recordsIdentity: Bool = true, reverseRunRows: Bool = false) throws {
        let outcomes = outcomes ?? entries.map { _ in [.completed] }
        try #require(outcomes.count == entries.count)
        var rows: [[String: Any]] = []
        var started = 0
        var completed = 0
        for (index, entry) in entries.enumerated() {
            for (offset, outcome) in outcomes[index].enumerated() {
                let number = offset + 1
                let id = entry.id ?? "entry-\(index + 1)"
                let leaves = outcome.leaves(entryID: id, number: number)
                started += leaves.count
                completed += leaves.count { ($0["completedUnattended"] as? Bool) == true }
                var row: [String: Any] = [
                    "entryID": id, "title": entry.title, "category": "small", "runNumber": number,
                    "baselineResult": outcome.baselineResult, "budget": 10, "budgetUnit": "aiCredits",
                    "costs": [String: Double](), "runsNotCoveredByBudget": [String](), "overBudget": false,
                    "wallTime": 1, "leaves": leaves,
                ]
                if let passed = outcome.baselinePassed { row["baselinePassed"] = passed }
                rows.append(row)
            }
        }
        var totals: [String: Any] = [
            "leavesStarted": started, "leavesCompletedUnattended": completed, "costs": [String: Double](),
            "agentRuns": started,
        ]
        if started > 0 { totals["shareCompletedUnattended"] = Double(completed) / Double(started) }
        var report: [String: Any] = [
            "harnessBuild": ["commit": String(repeating: "d", count: 40), "modified": false],
            "allowModified": false, "entryRuns": reverseRunRows ? Array(rows.reversed()) : rows,
            "categories": [["category": "small", "totals": totals]], "overall": totals,
        ]
        if recordsIdentity { report["setIdentity"] = ["name": setName, "entries": entries.map(\.identity)] }
        try JSONSerialization.data(withJSONObject: report).write(to: directory.appending(path: filename))
    }

    func compare(_ options: String...) async throws -> Invocation {
        try await run(["bench", "compare", "baseline report.json", "candidate report.json"] + options)
    }

    func run(_ arguments: [String]) async throws -> Invocation {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "agentos"),
            package.appending(path: ".build/debug/agentos"),
        ]
        let executable = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
                                      "Build the package's agentos executable before running CLI acceptance tests.")
        let stdout = directory.appending(path: "stdout.log")
        let stderr = directory.appending(path: "stderr.log")
        try Data().write(to: stdout)
        try Data().write(to: stderr)
        let output = try FileHandle(forWritingTo: stdout)
        defer { try? output.close() }
        let errors = try FileHandle(forWritingTo: stderr)
        defer { try? errors.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = output
        process.standardError = errors
        let finished = TestGate()
        process.terminationHandler = { _ in finished.open() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await finished.wait(for: "agentos \(arguments.joined(separator: " "))")
        return Invocation(status: process.terminationStatus,
                          stdout: try String(contentsOf: stdout, encoding: .utf8),
                          stderr: try String(contentsOf: stderr, encoding: .utf8))
    }

    struct Invocation {
        let status: Int32
        let stdout: String
        let stderr: String
        var diagnostic: String { stdout + "\n" + stderr }
    }

    private final class BundleMarker: NSObject {}
}
