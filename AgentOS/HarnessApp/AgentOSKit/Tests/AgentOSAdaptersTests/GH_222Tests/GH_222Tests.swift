// API: BenchmarkComparisonCommand.run(arguments:workingDirectory:) backs `agentos bench compare`.
// It reads paired report.json files with setIdentity, configurationParts and leaf
// configurationFingerprints, and prints Markdown or saves it with --out.
// BenchmarkComparisonCommand.renderEntries(_:) renders Regressions and entry outcomes for matched
// entries from each side's run results, independently of the CLI's equal-run-count validation.
// Criterion 3 (the HarnessApp README and Running benchmarks Help page) is reviewer-only.

import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_222Tests {
    @Test func lowerUnattendedRunSharesListRegressionsBeforeTheOtherEntries() async throws {
        // Failed baselines still count as repetitions: 2/4 improves to 3/4, and 1/2 ties 1/2.
        // Dropping those repetitions would instead misclassify both entries as regressions.
        let improved = Entry(id: "maple-search", baseline: [Run([true]), Run([true]), Run.failedBaseline, Run.failedBaseline],
                             candidate: [Run([true]), Run([true]), Run([true]), Run([false])])
        let tied = Entry(id: "spruce-export", baseline: [Run([true]), Run.failedBaseline],
                         candidate: [Run([false]), Run([true])])
        // The candidate completes more leaves, but fewer whole repetitions, than the baseline.
        let partial = Entry("cedar-filter", baseline: [[true], [true], [false]],
                            candidate: [[true, true, true, true, true], [true, false], [false]])
        let complete = Entry("birch-import", baseline: [[true], [true], [true]], candidate: [[false], [false], [false]])
        let markdown = try await Self.comparison([improved, tied, partial, complete], outputFile: "paired results.md")
        let sections = try Self.regressionSection(in: markdown)

        for regression in [partial, complete] {
            #expect(sections.body.contains(regression.id), "Missing regression \(regression.id):\n\(markdown)")
        }
        for other in [improved, tied] {
            #expect(!sections.body.contains(other.id), "Not a regression: \(other.id)")
            #expect(sections.after.contains(other.id), "Expected \(other.id) after Regressions:\n\(markdown)")
        }
        for entry in [improved, tied, partial, complete] {
            #expect(!sections.before.contains(entry.id), "Listed \(entry.id) before Regressions:\n\(markdown)")
        }
    }

    @Test func unequalRunCountsUseSharesForRegressionsAndOutcomes() async throws {
        let regressed = Entry("aspen-search", baseline: [[true], [true]],
                              candidate: [[true], [true], [true], [false]])
        let improved = Entry("alder-export", baseline: [[true], [false]], candidate: [[true]])
        let entries = [regressed, improved]
        let baseline = try await Self.reportJSON(entries, runs: \.baseline, build: Self.build)
        let candidate = try await Self.reportJSON(entries, runs: \.candidate, build: Self.build)
        let decoder = JSONDecoder()
        let baselineRuns = try decoder.decode(BenchmarkReport.self, from: baseline).entryRuns
        let candidateRuns = try decoder.decode(BenchmarkReport.self, from: candidate).entryRuns
        let markdown = BenchmarkComparisonCommand.renderEntries(entries.map { entry in
            (label: entry.id, baseline: baselineRuns.filter { $0.entryID == entry.id },
             candidate: candidateRuns.filter { $0.entryID == entry.id })
        })
        let sections = try Self.regressionSection(in: markdown)

        #expect(sections.body.contains(regressed.id), "2/2 to 3/4 must be a regression:\n\(markdown)")
        #expect(!sections.body.contains(improved.id), "1/2 to 1/1 must not be a regression:\n\(markdown)")
        #expect(sections.after.contains(improved.id), "The improved entry must appear after Regressions:\n\(markdown)")
        for (entry, outcome) in [(regressed, "Lost"), (improved, "Won")] {
            #expect(markdown.split(whereSeparator: \.isNewline).contains { line in
                line.contains(entry.id)
                    && line.range(of: "\\b\(outcome)\\b", options: [.regularExpression, .caseInsensitive]) != nil
            }, "Expected \(entry.id) to show \(outcome):\n\(markdown)")
        }
    }

    @Test func noLowerRunShareReportsThatNoEntryRegressed() async throws {
        let tied = Entry("juniper-login", baseline: [[true], [false]], candidate: [[false], [true]])
        let improved = Entry("willow-notes", baseline: [[false], [false]], candidate: [[true], [false]])
        let markdown = try await Self.comparison([tied, improved])
        let sections = try Self.regressionSection(in: markdown)

        let emptyMessage = #"\bno (?:benchmark )?(?:entr(?:y|ies) regressed|regressions)\b|\bnone (?:of the entries )?regressed\b|^\s*none\.?\s*$"#
        #expect(sections.body.range(of: emptyMessage, options: [.regularExpression, .caseInsensitive]) != nil,
                "The empty Regressions section must say no entry regressed:\n\(sections.body)")
        for entry in [tied, improved] {
            #expect(!sections.before.contains(entry.id) && !sections.body.contains(entry.id))
            #expect(sections.after.contains(entry.id))
        }
    }

    @Test func listsEachChangedConfigurationPartWithItsBaselineAndCandidateValues() async throws {
        let baseline = Self.parts(build: HarnessBuild(commit: "41f2aba0123456789", modified: false),
                                  policy: #"{"landingBatchSize":13,"maxAttempts":17,"maxParallelAgents":47}"#,
                                  role: .implementer, model: "fixture-model-sable", effort: "low",
                                  runtime: "copilot", version: "1.2.31", pipeline: "relay")
        let candidate = Self.parts(build: HarnessBuild(commit: "65f0bcd0123456789", modified: true),
                                   policy: #"{"landingBatchSize":23,"maxAttempts":29,"maxParallelAgents":47}"#,
                                   role: .decomposer, model: "fixture-model-indigo", effort: "high",
                                   runtime: "claude-code", version: "2.3.41", pipeline: "single-owner")
        let markdown = try await Self.comparison([
            Entry(id: "configuration-sample", baseline: [Run([true], parts: baseline)],
                  candidate: [Run([true], parts: candidate)])
        ], baselineBuild: baseline.harnessBuild, candidateBuild: candidate.harnessBuild)
        let rows = Self.comparisonRows(in: markdown)

        #expect(rows.contains { row in
            row.field.contains("harnessbuild") && row.left.contains("41f2aba") && row.right.contains("65f0bcd")
                && row.right.lowercased().contains("modified")
        }, "Expected the baseline build and the modified candidate build:\n\(markdown)")
        Self.expectChange(["landingbatchsize"], from: "13", to: "23", in: rows, output: markdown)
        Self.expectChange(["maxattempts"], from: "17", to: "29", in: rows, output: markdown)
        Self.expectChange(["role"], from: "implementer", to: "decomposer", in: rows, output: markdown)
        Self.expectChange(["model"], from: "fixture-model-sable", to: "fixture-model-indigo", in: rows, output: markdown)
        Self.expectChange(["effort"], from: "low", to: "high", in: rows, output: markdown)
        Self.expectChange(["runtime"], from: "copilot", to: "claude-code", in: rows, output: markdown)
        Self.expectChange(["runtime", "version"], from: "1.2.31", to: "2.3.41", in: rows, output: markdown)
        Self.expectChange(["pipeline"], from: "relay", to: "single-owner", in: rows, output: markdown)
        #expect(!rows.contains { $0.field.contains("maxparallelagents") },
                "Unchanged policy keys are not differences:\n\(markdown)")
    }

    @Test func configurationChangesInLaterRunsRetainValuesFromBothSides() async throws {
        let common = Self.parts(model: "fixture-model-shared")
        let baseline = Self.parts(model: "fixture-model-amber", version: "4.5.61")
        let candidate = Self.parts(model: "fixture-model-cobalt", version: "4.5.72")
        let markdown = try await Self.comparison([
            Entry(id: "repeated-configuration", baseline: [Run([true], parts: common), Run([true], parts: baseline)],
                  candidate: [Run([true], parts: common), Run([true], parts: candidate)])
        ])
        let rows = Self.comparisonRows(in: markdown)
        Self.expectChange(["model"], from: "fixture-model-amber", to: "fixture-model-cobalt", in: rows, output: markdown)
        Self.expectChange(["model"], from: "fixture-model-shared", to: "fixture-model-shared", in: rows, output: markdown)
        Self.expectChange(["runtime", "version"], from: "4.5.61", to: "4.5.72", in: rows, output: markdown)
    }

    @Test func unchangedPartsReportTheSameConfigurationDespiteDifferentOutcomes() async throws {
        let first = Self.parts(model: "fixture-model-same")
        let second = Self.parts(role: .decomposer, model: "fixture-decomposer-same")
        let markdown = try await Self.comparison([
            Entry(id: "stable-configuration", baseline: [Run([true], parts: first), Run([true], parts: second)],
                  candidate: [Run([false], parts: second), Run([true], parts: first)])
        ])

        let sameMessage = #"\b(?:configurations? (?:(?:are|is) )?(?:the )?(?:same|identical|match|unchanged)|same (?:run )?configurations?|no configuration (?:differences|changes))\b"#
        #expect(markdown.range(of: sameMessage, options: [.regularExpression, .caseInsensitive]) != nil,
                "The comparison must say that the configurations are the same:\n\(markdown)")
        #expect(!Self.comparisonRows(in: markdown).contains { $0.field == "role" || $0.field == "model" },
                "Changing the order in which the same configurations run is not a change to the parts:\n\(markdown)")
    }

    private struct Entry {
        let id: String
        let baseline: [Run]
        let candidate: [Run]

        init(id: String, baseline: [Run], candidate: [Run]) {
            self.id = id
            self.baseline = baseline
            self.candidate = candidate
        }

        init(_ id: String, baseline: [[Bool]], candidate: [[Bool]]) {
            self.init(id: id, baseline: baseline.map { Run($0) }, candidate: candidate.map { Run($0) })
        }
    }

    private struct Run {
        let leaves: [Bool]
        let parts: RunConfigurationParts
        let baselinePassed: Bool

        static var failedBaseline: Self { Self([], baselinePassed: false) }

        init(_ leaves: [Bool], parts: RunConfigurationParts = GH_222Tests.parts(), baselinePassed: Bool = true) {
            self.leaves = leaves
            self.parts = parts
            self.baselinePassed = baselinePassed
        }
    }

    private static let build = HarnessBuild(commit: "abcdef0123456789", modified: false)

    private static func parts(
        build: HarnessBuild = Self.build, policy: String = #"{"maxAttempts":3}"#, role: AgentRole = .implementer,
        model: String = "fixture-model-default", effort: String = "medium", runtime: String = "copilot",
        version: String = "1.0.17", pipeline: String = "relay"
    ) -> RunConfigurationParts {
        RunConfigurationParts(harnessBuild: build, effectivePolicyJSON: policy, role: role, model: model,
                              effort: effort, agentRuntimeName: runtime, agentRuntimeVersion: version,
                              pipelineVariant: pipeline)
    }

    private static func comparison(
        _ entries: [Entry], baselineBuild: HarnessBuild = Self.build, candidateBuild: HarnessBuild = Self.build,
        outputFile: String? = nil
    ) async throws -> String {
        let scratch = ProcessInfo.processInfo.environment["AGENTOS_GH222_SCRATCH"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        let directory = scratch.appending(path: "GH-222-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let baseline = "baseline report.json"
        let candidate = "candidate report.json"
        try await Self.reportJSON(entries, runs: \.baseline, build: baselineBuild).write(to: directory.appending(path: baseline))
        try await Self.reportJSON(entries, runs: \.candidate, build: candidateBuild).write(to: directory.appending(path: candidate))
        let arguments = [baseline, candidate] + (outputFile.map { ["--out", $0] } ?? [])
        let result = BenchmarkComparisonCommand.run(arguments: arguments, workingDirectory: directory)
        try #require(result.status == 0, "bench compare failed: \(result.output)")
        if let outputFile {
            return try String(contentsOf: directory.appending(path: outputFile), encoding: .utf8)
        }
        return result.output
    }

    private static func reportJSON(
        _ entries: [Entry], runs: KeyPath<Entry, [Run]>, build: HarnessBuild
    ) async throws -> Data {
        var inputs: [BenchmarkReport.EntryRun] = []
        for entry in entries {
            for (index, run) in entry[keyPath: runs].enumerated() {
                let ledger = try Ledger()
                let fingerprint = Hashing.sha256(Hashing.canonicalJSON(run.parts))
                for (offset, complete) in run.leaves.enumerated() {
                    let node = "leaf-\(offset)"
                    let agent = "agent-\(offset)"
                    let spec = NodeSpec(id: node, kind: .leaf, title: node, intent: "Replay benchmark work",
                                        acceptanceCriteria: ["Finish the work"])
                    var events: [EventKind] = [
                        .nodeCreated(spec: spec, ticket: node), .runStarted(run: agent, role: run.parts.role),
                        .runConfigurationRecorded(run: agent, fingerprint: fingerprint, parts: run.parts),
                        .runFinished(run: agent, outcome: "finished"),
                    ]
                    if complete {
                        events += [.landed(commit: "landed-\(offset)"), .phaseChanged(to: .proven)]
                    }
                    try await ledger.append(events.map {
                        LedgerEvent(node: node, by: .reconciler, kind: $0, at: Date(timeIntervalSince1970: 1_000))
                    })
                }
                inputs.append(BenchmarkReport.EntryRun(
                    entry: .init(id: entry.id, title: entry.id, category: .small, budget: 100),
                    runNumber: index + 1, baseline: run.baselinePassed ? .passed : .failed,
                    ledger: await ledger.allRecords(), wallTime: 0))
            }
        }
        let report = BenchmarkReport.build(from: inputs, allowModified: build.modified, harnessBuild: build)
        let encoded = try JSONEncoder().encode(report)
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let setName = "Paired comparison fixtures"
        let identityEntries = entries.map { entry -> [String: Any] in
            ["id": entry.id, "commit": "0123456789abcdef0123456789abcdef01234567",
             "ticket": ["title": entry.id, "description": "Replay \(entry.id)", "acceptanceCriteria": ["Finish the work"]]]
        }
        fields["setIdentity"] = ["name": setName, "entries": identityEntries]
        fields["setName"] = setName
        let data = try JSONSerialization.data(withJSONObject: fields)
        let saved = try JSONDecoder().decode(BenchmarkReport.self, from: data)
        for entry in entries {
            for (index, run) in entry[keyPath: runs].enumerated() {
                let result = try #require(saved.entryRuns.first { $0.entryID == entry.id && $0.runNumber == index + 1 })
                try #require(result.baselinePassed == run.baselinePassed)
                try #require(result.leaves.count == run.leaves.count)
                try #require(result.leaves.count(where: \.completedUnattended) == run.leaves.count(where: { $0 }),
                             "The report fixture must score its leaves before comparing entry outcomes.")
                let fingerprint = Hashing.sha256(Hashing.canonicalJSON(run.parts))
                try #require(result.leaves.allSatisfy { $0.configurationFingerprints.contains(fingerprint) })
                if !run.leaves.isEmpty {
                    try #require(saved.configurationParts?[fingerprint] == run.parts)
                }
            }
        }
        return data
    }

    private static func regressionSection(in markdown: String) throws -> (before: String, body: String, after: String) {
        let lines = markdown.components(separatedBy: .newlines)
        func heading(_ line: String) -> (level: Int, title: String)? {
            let level = line.prefix { $0 == "#" }.count
            let rest = line.dropFirst(level)
            guard (1...6).contains(level), rest.first?.isWhitespace == true else { return nil }
            return (level, rest.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#*"))))
        }
        let start = try #require(lines.firstIndex { heading($0)?.title.lowercased() == "regressions" },
                                 "Missing Regressions heading:\n\(markdown)")
        let level = try #require(heading(lines[start])?.level)
        let following = lines.indices.dropFirst(start + 1)
        let end = following.first { index in heading(lines[index]).map { $0.level <= level } ?? false } ?? lines.endIndex
        return (lines[..<start].joined(separator: "\n"), lines[(start + 1)..<end].joined(separator: "\n"),
                lines[end...].joined(separator: "\n"))
    }

    private typealias ComparisonRow = (field: String, left: String, right: String)

    private static func comparisonRows(in markdown: String) -> [ComparisonRow] {
        var columns: (left: Int, right: Int)?
        var rows: [ComparisonRow] = []
        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("|"), line.hasSuffix("|") else {
                columns = nil
                continue
            }
            let cells = line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if let lhs = cells.firstIndex(where: { $0.lowercased().contains("baseline") }),
               let rhs = cells.firstIndex(where: { $0.lowercased().contains("candidate") }), lhs != rhs {
                columns = (lhs, rhs)
            } else if let columns, cells.indices.contains(columns.left), cells.indices.contains(columns.right) {
                let field = cells.indices.filter { $0 != columns.left && $0 != columns.right }
                    .map { cells[$0] }.joined().lowercased().filter { $0.isLetter || $0.isNumber }
                if !field.isEmpty { rows.append((field, cells[columns.left], cells[columns.right])) }
            }
        }
        return rows
    }

    private static func expectChange(
        _ labels: [String], from: String, to: String, in rows: [ComparisonRow], output: String,
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) {
        func shows(_ value: String, in cell: String) -> Bool {
            let pattern = #"(?<![\p{L}\d])"# + NSRegularExpression.escapedPattern(for: value) + #"(?![\p{L}\d])"#
            return cell.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        #expect(rows.contains { row in
            labels.contains(where: { row.field.contains($0) }) && shows(from, in: row.left) && shows(to, in: row.right)
                && (from == to || (!shows(to, in: row.left) && !shows(from, in: row.right)))
        }, "Expected \(labels.joined(separator: "/")) to show baseline \(from) and candidate \(to):\n\(output)",
           sourceLocation: sourceLocation)
    }
}
