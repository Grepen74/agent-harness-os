// Expected API: agentos bench uses the runtime-aware BenchmarkRunner.run entry point.
// For offline replay it accepts a BenchmarkEnvironment, a runtime executable lookup by ID, and a
// team factory given that executable and the effective policy for the entry. report.md names
// the selected runtime and shows the cost with its unit in each entry's section.
// Criterion 5 (Help > Running benchmarks documentation) is checked against the diff, not tested.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_268Tests {
    enum Selection: String, CaseIterable, Sendable {
        case copilot
        case claudeCode = "claude-code"

        var flags: [String] { ["--runtime", rawValue] }
        var unit: RunCostUnit { self == .copilot ? .aiCredits : .usd }
        var cost: Double { self == .copilot ? 2.5 : 0.375 }
        var displayCost: String { self == .copilot ? "2.5 AI credits" : "0.375 USD" }
        var version: String { self == .copilot ? "1.0.117" : "2.1.50" }
    }

    @Test(arguments: [nil, Selection.copilot, Selection.claudeCode])
    func selectedRuntimeRunsEveryRunnableEntryAndReportNamesItWithItsCost(_ option: Selection?) async throws {
        let selection = option ?? .copilot
        let fixture = try Fixture()
        defer { fixture.remove() }
        let commit = try await fixture.createSource()
        try fixture.writeSet(commit: commit, includeUncloneableEntry: true)
        let copilot = RecordingRuntime(.copilot)
        let claude = RecordingRuntime(.claudeCode)
        let executables = try fixture.runtimeExecutables()
        let result = try await withHangGuard("run bench with \(selection.rawValue)") {
            await BenchmarkRunner.run(
                arguments: fixture.arguments + (option?.flags ?? []), workingDirectory: fixture.root,
                harnessBuild: Fixture.build, login: "benchmark-tester", environment: fixture.environment,
                locateRuntime: { executables[$0] },
                makeTeam: { executable, policy in
                    let runtime: RecordingRuntime
                    switch executable {
                    case executables[Selection.copilot.rawValue]: runtime = copilot
                    case executables[Selection.claudeCode.rawValue]: runtime = claude
                    default:
                        Issue.record("Unexpected benchmark runtime executable: \(executable)")
                        return nil
                    }
                    #expect(policy.agentRuntime == runtime.name)
                    return runtime.team
                })
        }
        try #require(result.status == 0, "\(result.output)")
        let chosen = selection == .copilot ? copilot : claude
        let other = selection == .copilot ? claude : copilot
        let requests = await chosen.requests
        #expect(await other.requests.isEmpty, "The benchmark also invoked the unselected runtime")
        try #require(!requests.isEmpty, "The benchmark never invoked \(selection.rawValue)")

        let report = try fixture.readReport()
        let markdown = try fixture.readMarkdown()
        for entry in Fixture.entries {
            #expect(requests.contains { $0.prompt.contains(entry.title) }, "No runtime request for \(entry.title)")
            let row = try #require(report.entryRuns.first { $0.entryID == entry.id }, "Missing report entry \(entry.id)")
            #expect(row.baselinePassed == true, "\(row.reason ?? row.baselineResult)")
            #expect(row.costs == [selection.unit: selection.cost])
            let section = try #require(Self.reportSection(entry.id, in: markdown))
            #expect(Self.namesRuntime(selection, in: section), "Missing \(selection.rawValue) in \(entry.id): \(section)")
            #expect(section.contains(selection.displayCost), "Missing \(selection.displayCost) in \(entry.id): \(section)")
        }

        let blocked = try #require(report.entryRuns.first { $0.entryID == Fixture.uncloneable.id })
        try #require(blocked.baselinePassed != true)
        #expect(blocked.costs.isEmpty)
        let blockedSection = try #require(Self.reportSection(blocked.entryID, in: markdown))
        #expect(Self.namesRuntime(selection, in: blockedSection), "An entry without agent runs still names its runtime")
    }

    @Test(arguments: InvalidRuntime.allCases)
    func invalidRuntimePrintsUsageAndBothChoicesWithoutStartingReplay(_ invalid: InvalidRuntime) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSet()
        let result = await BenchmarkCommand.run(
            arguments: fixture.arguments + invalid.flags, workingDirectory: fixture.root,
            harnessBuild: Fixture.build
        ) { _ in
            Issue.record("Replay started with invalid --runtime arguments: \(invalid.flags)")
        }
        let diagnostic = result.output.lowercased()
        #expect(result.status == 2)
        #expect(diagnostic.contains("usage"))
        #expect(diagnostic.contains("--runtime"))
        #expect(diagnostic.contains("copilot"))
        #expect(diagnostic.contains("claude-code"))
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test func missingClaudeCodeTellsTheUserToInstallItWithoutStartingAnyEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSet()
        let result = try await withHangGuard("reject bench when Claude Code is missing") {
            await BenchmarkRunner.run(
                arguments: fixture.arguments + Selection.claudeCode.flags, workingDirectory: fixture.root,
                harnessBuild: Fixture.build, login: "benchmark-tester",
                environment: fixture.environmentThatMustNotStart,
                locateRuntime: { $0 == Selection.copilot.rawValue ? "/fixture/copilot" : nil },
                makeTeam: { _, _ in
                    Issue.record("Created a team despite the missing Claude Code executable")
                    return nil
                })
        }
        let diagnostic = result.output.lowercased()
        #expect(result.status == 1)
        #expect(diagnostic.range(of: #"\binstall\b[^\n.!?]*\bclaude code\b"#, options: .regularExpression) != nil,
                "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    enum InvalidRuntime: CaseIterable, Sendable {
        case unknown, repeated, missing, followedByOption

        var flags: [String] {
            switch self {
            case .unknown: ["--runtime", "not-a-runtime"]
            case .repeated: ["--runtime", "claude-code", "--runtime", "copilot"]
            case .missing: ["--runtime"]
            case .followedByOption: ["--runtime", "--allow-modified"]
            }
        }
    }

    private static func reportSection(_ id: String, in markdown: String) -> String? {
        let lines = markdown.split(separator: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("### \(id):") }) else { return nil }
        let body = lines.dropFirst(start + 1).prefix { !$0.hasPrefix("## ") && !$0.hasPrefix("### ") }
        return ([lines[start]] + body).joined(separator: "\n")
    }

    private static func namesRuntime(_ selection: Selection, in section: String) -> Bool {
        let words = section.lowercased().split { !$0.isLetter && $0 != "-" }
        return words.contains(Substring(selection.rawValue))
    }
}
