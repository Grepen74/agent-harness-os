// API: `agentos lessons` delegates argv after "lessons" to AgentOSAdapters.LessonsCommand
// .run(arguments:workingDirectory:storageRoot:runtime:decodeSuggestions:), returning CLI status and output.
// The optional decoder maps a successful runtime reply and its group keys to report-ready suggestions.
// Tests inject a decoder so they can exercise the real agent request without fixing its prompt or reply format.
// Parent criterion 7 (README documentation) is diff-only; parent criterion 8 (Help) belongs to the docs sibling.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_254Tests {
    @Test func explicitRepoSelectsItsLedgerAndOmittedRepoUsesTheWorkingDirectory() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let other = try fixture.makeRepo(named: "other checkout")
        try await fixture.record(Self.recurrence("OtherTests.runs", marker: "Other checkout lesson"), in: other)
        try await fixture.record(Self.recurrence("PrimaryTests.runs", marker: "Primary checkout lesson"))

        let explicit = "explicit lessons.md"
        let result = try await fixture.run(
            ["../\(other.lastPathComponent)", "--out", explicit], from: fixture.repo, runtime: Runtime())
        #expect(result.status == 0, "\(result.output)")
        let explicitReport = try fixture.report(explicit, in: fixture.repo)
        #expect(explicitReport.contains("Other checkout lesson"))
        #expect(!explicitReport.contains("Primary checkout lesson"))
        #expect(!FileManager.default.fileExists(atPath: other.appending(path: explicit).path))

        let implicit = "current lessons.md"
        let current = try await fixture.run(["--out", implicit], from: fixture.repo, runtime: Runtime())
        #expect(current.status == 0, "\(current.output)")
        let implicitReport = try fixture.report(implicit, in: fixture.repo)
        #expect(implicitReport.contains("Primary checkout lesson"))
        #expect(!implicitReport.contains("Other checkout lesson"))
    }

    @Test func markdownShowsEvidenceSuggestionPlacementConfidenceAndHowToAdoptTheRule() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reports = [21, 31, 21, 31, 21, 31, 21].enumerated().map { offset, ticket in
            Hit("ClockTests.waits", "Wall clock dependency marker \(offset + 101)", ticket: ticket)
        }
        let stored = try await fixture.record(reports)
        let runtime = Runtime()

        let result = try await fixture.run(["--out", Fixture.reportName], runtime: runtime)

        #expect(result.status == 0, "\(result.output)")
        let report = try fixture.report()
        let key = try #require(await runtime.groupKeys.sorted().first)
        #expect(Self.hasMarkdownStructure(report), "Expected a Markdown report: \(report)")
        #expect(report.contains(key))
        #expect(report.lowercased().range(
            of: #"\b(count|occurrences|reports)\W{0,12}7\b|\b7\b\W{0,12}(occurrences|reports|times)\b"#,
            options: .regularExpression) != nil, "The count is seven even when fewer examples are displayed: \(report)")
        for ticket in ["GH-21", "GH-31"] {
            #expect(report.contains(ticket))
        }
        let shown = stored.filter { report.contains($0.text) }
        #expect(!shown.isEmpty, "The report must show ledger evidence")
        #expect(shown.count <= 5, "Show at most five examples for a group")
        for example in shown {
            #expect(Self.hasLedgerReference(to: example, in: report), "Missing ledger reference for \(example.text)")
        }
        #expect(report.contains(Runtime.rule))
        #expect(report.contains("AGENTS.md"))
        #expect(report.range(of: #"\b(low|medium|high)\b"#, options: [.caseInsensitive, .regularExpression]) != nil,
                "The report must show a confidence level: \(report)")
        let adoption = report.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(adoption.range(of: #"\b(pull request.{0,120}\brule|rule.{0,120}\bpull request)\b"#,
                               options: .regularExpression) != nil,
                "Explain that a person adopts the lesson by opening a pull request with the rule: \(report)")
    }

    @Test(arguments: [false, true])
    func noRecurringProblemsWritesAnEmptyFindingsReportWithoutLaunchingAnAgent(_ hasLedger: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        if hasLedger {
            try await fixture.record([
                Hit("ClockTests.oneTicket", "Same single ticket", ticket: 21),
                Hit("ClockTests.oneTicket", "Same single ticket", ticket: 21),
                Hit("ClockTests.oneTicket", "Same single ticket", ticket: 21),
                Hit("ClockTests.twoOccurrences", "Only two reports", ticket: 21),
                Hit("ClockTests.twoOccurrences", "Only two reports", ticket: 31),
            ])
        }
        let before = try fixture.snapshot()
        let runtime = Runtime()

        let result = try await fixture.run(["--out", Fixture.reportName], runtime: runtime)

        #expect(result.status == 0, "\(result.output)")
        let report = try fixture.report()
        #expect(report.localizedCaseInsensitiveContains("no recurring problems"), "\(report)")
        #expect(await runtime.requests.isEmpty)
        #expect(try fixture.snapshot(excludingReportIn: fixture.repo) == before)
    }

    @Test func onlyTheReportIsWrittenAndTheReadOnlyAgentReceivesOnlyGroupedEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let groupedMarker = "Grouped lesson evidence"
        let grouped = Self.recurrence("ClockTests.waits", marker: groupedMarker)
        let unrelated = Hit("ClockTests.unrelated", "Ungrouped ledger detail", ticket: 21)
        try await fixture.record(grouped + [unrelated])
        let storageSentinel = "Existing harness artifact exclusive to the fixture"
        try Data(storageSentinel.utf8).write(to: fixture.storage.appending(path: "existing-agent.log"))
        let before = try fixture.snapshot(excludingHarnessStorage: true)
        let runtime = Runtime()

        let result = try await fixture.run(["--out", "../\(Fixture.reportName)"], runtime: runtime)

        #expect(result.status == 0, "\(result.output)")
        #expect(try fixture.report(in: fixture.root).contains(Runtime.rule))
        #expect(try fixture.snapshot(excludingReportIn: fixture.root, excludingHarnessStorage: true) == before,
                "Only the report may change outside harness storage, including in the checkout and Git metadata")
        #expect(try String(contentsOf: fixture.storage.appending(path: "existing-agent.log"), encoding: .utf8) == storageSentinel)
        let requests = await runtime.requests
        try #require(!requests.isEmpty, "A qualifying group needs an agent suggestion")
        #expect(requests.contains { $0.prompt.contains(groupedMarker) },
                "The agent should receive examples from the recurring group")
        for request in requests {
            #expect(request.deniedTools.contains("write"))
            #expect(request.deniedTools.contains("shell"))
            #expect(request.extraReadableDirectories.isEmpty)
            let workingPath = request.workingDirectory.resolvingSymlinksInPath().path
            for directory in [fixture.repo, fixture.storage] {
                let path = directory.resolvingSymlinksInPath().path
                #expect(workingPath != path && !workingPath.hasPrefix(path + "/"))
            }
            #expect(!request.prompt.contains(unrelated.text))
            #expect(!request.prompt.contains(unrelated.name))
            #expect(!request.prompt.contains(storageSentinel))
        }
        try await fixture.expectClaimedLessonRun(runtime: runtime)
    }

    @Test func failedAgentStillWritesEveryGroupWithTheFailureReasonAndExitsOne() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.record(
            Self.recurrence("ClockTests.waits", marker: "Clock lesson evidence") +
            Self.recurrence("CacheTests.flushes", marker: "Cache lesson evidence"))
        let before = try fixture.snapshot(excludingHarnessStorage: true)
        let runtime = Runtime(failure: "Fixture runtime lost its connection")

        let result = try await fixture.run(["--out", Fixture.reportName], runtime: runtime)

        #expect(result.status == 1, "\(result.output)")
        let report = try fixture.report()
        #expect(!(await runtime.requests).isEmpty, "The failure must come from the agent run")
        #expect(report.contains("Clock lesson evidence"))
        #expect(report.contains("Cache lesson evidence"))
        let failure = "No suggestion: the agent run failed (Fixture runtime lost its connection). Run agentos lessons again."
        #expect(report.replacingOccurrences(of: "`", with: "").components(separatedBy: failure).count - 1 == 2)
        #expect(!report.contains(Runtime.rule))
        #expect(try fixture.snapshot(excludingReportIn: fixture.repo, excludingHarnessStorage: true) == before)
        try await fixture.expectClaimedLessonRun(runtime: runtime)
    }

    @Test(arguments: InvalidInput.allCases)
    private func invalidInputPrintsUsageAndWritesNothing(_ input: InvalidInput) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.record(Self.recurrence("ClockTests.waits", marker: "Would qualify without usage error"))
        if input == .unreadableKnownDirectory {
            try FileManager.default.createDirectory(at: fixture.repo.appending(path: "not a file"),
                                                    withIntermediateDirectories: false)
        }
        let before = try fixture.snapshot()
        let runtime = Runtime()

        let result = try await fixture.run(input.arguments, runtime: runtime)

        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.localizedCaseInsensitiveContains("usage"), "\(result.output)")
        #expect(result.output.contains(input.option), "\(result.output)")
        #expect(await runtime.requests.isEmpty)
        #expect(try fixture.snapshot() == before, "Invalid usage must not produce even a partial or default report")
    }

    @Test func executableLessonsDispatchReturnsTheUsageErrorForMissingOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let executable = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "agentos")
        try #require(FileManager.default.isExecutableFile(atPath: executable.path),
                     "Expected SwiftPM's agentos executable next to the test bundle")

        let result = try await ProcessRunner.run(executable.path, ["lessons"], in: fixture.root,
                                                 timeout: HangGuard.timeout, environmentPolicy: .harness)

        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.localizedCaseInsensitiveContains("usage"), "\(result.output)")
        #expect(result.output.contains("agentos lessons"), "\(result.output)")
        #expect(result.output.contains("--out"), "\(result.output)")
    }

    @Test func sinceDateExcludesOlderOccurrencesButKeepsRecurrencesOnTheCutoffDay() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cutoffDay = Self.markedDay.addingTimeInterval(43_200)
        let mixedMarker = "Mixed-date clock evidence"
        let recentMarker = "Cutoff-day cache evidence"
        let mixed = Self.recurrence("ClockTests.waits", marker: mixedMarker, at: cutoffDay)
        try await fixture.record([
            Hit("ClockTests.waits", "Old clock occurrence", ticket: 21, at: cutoffDay.addingTimeInterval(-172_800)),
            mixed[1], mixed[2],
        ] + Self.recurrence("CacheTests.flushes", marker: recentMarker, at: cutoffDay))

        let result = try await fixture.run(["--since", "2025-02-10", "--out", Fixture.reportName], runtime: Runtime())

        #expect(result.status == 0, "\(result.output)")
        let report = try fixture.report()
        #expect(report.contains(recentMarker), "Occurrences on the cutoff day still count")
        #expect(!report.contains(mixedMarker) && !report.contains("Old clock occurrence"),
                "Two in-range occurrences cannot qualify using a third occurrence from before --since")
    }

    @Test(arguments: [KnownLesson.Status.promoted, .rejected])
    func readableKnownFileSuppressesMarkedLessonsUntilTheyRecur(_ status: KnownLesson.Status) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let name = "ClockTests.waits"
        let older = Self.markedDay.addingTimeInterval(-86_400)
        let markedEvidence = "Previously marked clock evidence"
        let unmarkedEvidence = "Unmarked cache evidence"
        try await fixture.record(Self.recurrence(name, marker: markedEvidence, at: older))
        let key = try await fixture.onlyLessonKey()
        try await fixture.record(Self.recurrence("CacheTests.flushes", marker: unmarkedEvidence, at: older))
        let knownFile = "known lessons.json"
        let known = KnownLesson(key: key, status: status, markedAt: Self.markedDay)
        try Hashing.canonicalJSON([known]).write(to: fixture.repo.appending(path: knownFile))
        let runtime = Runtime()

        let suppressed = try await fixture.run(["--known", knownFile, "--out", Fixture.reportName], runtime: runtime)

        #expect(suppressed.status == 0, "Expected a readable --known file to be accepted: \(suppressed.output)")
        let suppressedReport = try fixture.report()
        #expect(suppressedReport.contains(unmarkedEvidence), "The mark must not suppress unrelated lessons")
        #expect(!suppressedReport.contains(markedEvidence), "Do not propose a marked lesson based on old evidence")

        let freshMarker = "Clock evidence after the mark"
        try await fixture.record(Self.recurrence(name, marker: freshMarker,
                                                 at: Self.markedDay.addingTimeInterval(86_400)))
        let freshReport = "lessons after recurrence.md"

        let recurring = try await fixture.run(["--known", knownFile, "--out", freshReport], runtime: runtime)

        #expect(recurring.status == 0, "\(recurring.output)")
        #expect(try fixture.report(freshReport).contains(freshMarker), "A fresh recurrence must be reported again")
    }

    private enum InvalidInput: CaseIterable {
        case missingOutput, danglingOutput, unreadableKnownFile, unreadableKnownDirectory, malformedDate

        var option: String {
            switch self {
            case .missingOutput, .danglingOutput: "--out"
            case .unreadableKnownFile, .unreadableKnownDirectory: "--known"
            case .malformedDate: "--since"
            }
        }

        var arguments: [String] {
            switch self {
            case .missingOutput: []
            case .danglingOutput: [option]
            case .unreadableKnownFile: ["--out", Fixture.reportName, option, "file does not exist.json"]
            case .unreadableKnownDirectory: ["--out", Fixture.reportName, option, "not a file"]
            case .malformedDate: ["--out", Fixture.reportName, option, "not-a-date"]
            }
        }
    }

    private final class BundleMarker: NSObject {}
}
