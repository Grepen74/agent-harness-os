import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

extension GH_207Tests {
    private static var build: HarnessBuild { .init(commit: "abcdef0123456789", modified: false) }

    struct Fixture {
        private let ledger: Ledger

        init() async throws {
            ledger = try Ledger()
            let root = NodeSpec(id: "root", kind: .composite, title: "Benchmark requirement",
                                intent: "Measure benchmark costs", acceptanceCriteria: ["Report costs by unit"])
            try await add("root", .nodeCreated(spec: root, ticket: "REQ-207"), .phaseChanged(to: .split))
        }

        func leaf(_ id: NodeID) async throws {
            let leaf = NodeSpec(id: id, parent: "root", kind: .leaf, title: "Leaf \(id)",
                                intent: "Measure leaf costs", acceptanceCriteria: ["Report the leaf's costs"])
            try await add(id, .nodeCreated(spec: leaf, ticket: "T-\(id)"))
        }

        func preview(_ id: RunID, costs: [RunCostUnit: Double]) async throws {
            try await add(nil, .previewStarted(ticket: "REQ-207", node: "root", run: id),
                          .runUsageRecorded(run: id, usage: RunUsage(costs: costs)),
                          .previewFinished(ticket: "REQ-207", run: id, outcome: "finished"))
        }

        func run(_ id: RunID, on node: NodeID, costs: [RunCostUnit: Double]) async throws {
            try await run(id, on: node, usage: .runUsageRecorded(run: id, usage: RunUsage(costs: costs)))
        }

        func run(_ id: RunID, on node: NodeID, credits: Double) async throws {
            try await run(id, on: node, usage: .agentCreditsRecorded(run: id, credits: credits))
        }

        private func run(_ id: RunID, on node: NodeID, usage: EventKind) async throws {
            try await add(node, .runStarted(run: id, role: .implementer), usage, .runFinished(run: id, outcome: "finished"))
        }

        func prove(_ node: NodeID) async throws {
            try await add(node, .landed(commit: "landed-\(node)"), .phaseChanged(to: .proven))
        }

        func input(id: String, number: Int = 1, category: BenchmarkReport.Category = .small,
                   budget: Double = 100, unit: RunCostUnit = .aiCredits) async -> BenchmarkReport.EntryRun {
            let entry = BenchmarkReport.Entry(id: id, title: "Benchmark \(id)", category: category,
                                              budget: budget, budgetUnit: unit)
            return BenchmarkReport.EntryRun(entry: entry, runNumber: number, baseline: .passed,
                                            ledger: await ledger.allRecords(), wallTime: 1.25)
        }

        private func add(_ node: NodeID?, _ kinds: EventKind...) async throws {
            try await ledger.append(kinds.map {
                LedgerEvent(node: node, by: .reconciler, kind: $0, at: Date(timeIntervalSince1970: 1_000))
            })
        }
    }

    static func report(_ inputs: [BenchmarkReport.EntryRun]) -> BenchmarkReport {
        BenchmarkReport.build(from: inputs, allowModified: false, harnessBuild: Self.build)
    }

    static func runSet(entries: [(String, String)], start: @escaping @Sendable (BenchmarkPlan) async throws -> Void)
        async throws -> BenchmarkCommandResult {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rows = entries.map { id, budget in
            """
            {"id":"\(id)","repository":".","commit":"abcdef","category":"small","budget":\(budget),
             "ticket":{"title":"Benchmark \(id)","description":"Test budget decoding","acceptanceCriteria":["Decode the budget"]}}
            """
        }
        let data = Data(#"{"name":"Budget fixtures","entries":["#.utf8)
            + Data(rows.joined(separator: ",").utf8) + Data("]}".utf8)
        try data.write(to: directory.appending(path: "set.json"))
        return await BenchmarkCommand.run(arguments: ["bench", "set.json", "--out", "output"],
                                          workingDirectory: directory, harnessBuild: Self.build, start: start)
    }

    static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GH-207-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    static func expectCosts(in report: BenchmarkReport, sourceLocation: Testing.SourceLocation = #_sourceLocation) throws {
        let first = try #require(report.entryRuns.first { $0.entryID == "mixed" && $0.runNumber == 1 })
        let second = try #require(report.entryRuns.first { $0.entryID == "mixed" && $0.runNumber == 2 })
        let interface = try #require(report.entryRuns.first { $0.entryID == "interface" })
        #expect(first.costs == [.aiCredits: 10, .usd: 1.5], sourceLocation: sourceLocation)
        #expect(second.costs == [.aiCredits: 4, .usd: 2.5], sourceLocation: sourceLocation)
        #expect(interface.costs == [.aiCredits: 2, .usd: 0.75], sourceLocation: sourceLocation)
        let alpha = try #require(first.leaves.first { $0.nodeID == "alpha" })
        let beta = try #require(first.leaves.first { $0.nodeID == "beta" })
        #expect(alpha.proven && beta.proven, "The fixture must exercise the proven-leaf path.")
        #expect(alpha.costs == [.aiCredits: 6, .usd: 0.75], sourceLocation: sourceLocation)
        #expect(beta.costs == [.aiCredits: 3, .usd: 0.5], sourceLocation: sourceLocation)
        let small = try #require(report.categories.first { $0.category == .small })
        let ui = try #require(report.categories.first { $0.category == .ui })
        #expect(small.totals.costs == [.aiCredits: 14, .usd: 4], sourceLocation: sourceLocation)
        #expect(ui.totals.costs == [.aiCredits: 2, .usd: 0.75], sourceLocation: sourceLocation)
        #expect(report.overall.costs == [.aiCredits: 16, .usd: 4.75], sourceLocation: sourceLocation)
    }

    static func section(_ heading: String, in markdown: String) throws -> String {
        let lines = markdown.components(separatedBy: .newlines)
        let start = try #require(lines.firstIndex(of: heading), "Missing report section \(heading)")
        return lines.dropFirst(start + 1).prefix { !$0.hasPrefix("#") }.joined(separator: "\n")
    }

    static func row(_ leadingCell: String, in section: String) throws -> String {
        try #require(section.components(separatedBy: .newlines).first { $0.hasPrefix("| \(leadingCell) |") },
                     "Missing report row \(leadingCell)")
    }

    static func expectMarkdownCost(_ credits: Decimal, _ dollars: Decimal, in text: String,
                                   sourceLocation: Testing.SourceLocation = #_sourceLocation) {
        for (amount, label) in [(credits, "AI credits"), (dollars, "USD")] {
            let value = NSDecimalNumber(decimal: amount).stringValue
            let suffix = value.contains(".") ? "0*" : #"(?:\.0+)?"#
            let pattern = #"(?<![\d.])"# + NSRegularExpression.escapedPattern(for: value) + suffix + #"\s+"# + label + #"\b"#
            #expect(text.range(of: pattern, options: .regularExpression) != nil,
                    "Expected \(value) \(label) in: \(text)", sourceLocation: sourceLocation)
        }
    }

    // The pre-unit report schema, independent of today's encoder.
    static let legacyReport = """
        {
          "harnessBuild": {"commit":"abcdef0123456789","modified":false},
          "allowModified": false,
          "entryRuns": [
            {
              "entryID":"old-entry","title":"Legacy benchmark","category":"small","runNumber":1,
              "baselineResult":"passed","baselinePassed":true,"budget":20.5,"aiCredits":12.5,
              "overBudget":false,"wallTime":1.25,"leaves":[
                {"nodeID":"first","ticket":"T-first","title":"First leaf","proven":true,
                 "completedUnattended":true,"stopReason":"Done","integration":false,
                 "aiCredits":4.25,"agentRuns":1,"landingAttempts":1,"configurationFingerprints":[]}
              ]
            },
            {
              "entryID":"old-ui","title":"Legacy UI benchmark","category":"ui","runNumber":1,
              "baselineResult":"passed","baselinePassed":true,"budget":20.5,"aiCredits":3.5,
              "overBudget":false,"wallTime":1.25,"leaves":[
                {"nodeID":"display","ticket":"T-display","title":"Display leaf","proven":true,
                 "completedUnattended":true,"stopReason":"Done","integration":false,
                 "aiCredits":3.5,"agentRuns":1,"landingAttempts":1,"configurationFingerprints":[]}
              ]
            }
          ],
          "categories":[
            {"category":"small","totals":{"leavesStarted":1,"leavesCompletedUnattended":1,
             "shareCompletedUnattended":1,"aiCredits":12.5,"agentRuns":2}},
            {"category":"ui","totals":{"leavesStarted":1,"leavesCompletedUnattended":1,
             "shareCompletedUnattended":1,"aiCredits":3.5,"agentRuns":1}}
          ],
          "overall":{"leavesStarted":2,"leavesCompletedUnattended":2,
           "shareCompletedUnattended":1,"aiCredits":16,"agentRuns":3}
        }
        """
}
