// Expected API: report.json decodes as BenchmarkReport with optional setName and
// configurationParts ([fingerprint: RunConfigurationParts]). EntryResult.setEntry
// optionally contains the one-based set position, original optional id, repository,
// commit, and BenchmarkTicket. Existing entry IDs and replay clone URLs are separate.
// Criterion 4 (README and Help documentation) is checked against the diff, not tested.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_220Tests {
    @Test func reportRecordsTheOriginalSetEntryForEachRepetition() async throws {
        let directory = try Self.fixtureDirectory()
        defer { Self.cleanUp(directory) }
        let setFile = directory.appending(path: "set.json")
        let output = directory.appending(path: "output")
        let set = Self.inputSet
        try JSONEncoder().encode(set).write(to: setFile)
        let offline = OfflineReplay()
        let runner = BenchmarkRunner(
            team: AgentTeam(name: "Offline report fixture", decomposer: offline, testAuthor: offline, implementer: offline),
            harness: HarnessSettings(), harnessBuild: Self.build, login: "benchmark-tester",
            environment: BenchmarkEnvironment(
                applicationSupportDirectory: directory.appending(path: "unused-personal-storage"),
                git: { _, _ in throw AgentFailure(Self.cloneFailure) },
                trackerTransport: offline))
        try await withHangGuard("write the benchmark set identity report") {
            try await runner.run(arguments: [setFile.path, "--out", output.path, "--runs", "2"])
        }

        let report = try Self.readReport(in: output)
        try #require(report.entryRuns.count == 4)
        try #require(report.entryRuns.allSatisfy { $0.reason?.contains(Self.cloneFailure) == true })
        #expect(report.setName == set.name)
        // A blocker runs before the first entry; its position must still come from the set.
        for (index, entry) in set.entries.enumerated() {
            for repetition in 1...2 {
                let run = try #require(report.entryRuns.first {
                    $0.title == entry.ticket.title && $0.runNumber == repetition
                })
                let identity = try #require(run.setEntry, "Missing set identity for \(entry.ticket.title), run \(repetition)")
                #expect(identity.position == index + 1)
                #expect(identity.id == entry.id)
                #expect(identity.repository == entry.repository)
                #expect(identity.commit == entry.commit)
                #expect(identity.ticket.title == entry.ticket.title)
                #expect(identity.ticket.description == entry.ticket.description)
                #expect(identity.ticket.acceptanceCriteria == entry.ticket.acceptanceCriteria)
            }
        }
    }

    @Test func reportResolvesEveryLeafFingerprintToItsRecordedConfiguration() async throws {
        let directory = try Self.fixtureDirectory()
        defer { Self.cleanUp(directory) }
        let owner = RunConfigurationParts(
            harnessBuild: Self.build, effectivePolicyJSON: #"{"guesswork":"ask"}"#,
            role: .owner, model: "build-model", effort: "low",
            agentRuntimeName: "copilot", agentRuntimeVersion: "1.0.117", pipelineVariant: "single-owner")
        let diagnoser = RunConfigurationParts(
            harnessBuild: Self.build, effectivePolicyJSON: #"{"guesswork":"assume-and-report"}"#,
            role: .diagnoser, model: "diagnosis-model", effort: "high",
            agentRuntimeName: "claude-code", agentRuntimeVersion: "2.0.8", pipelineVariant: "single-owner")
        let runA = try await Self.entryRun(id: "alpha", configurations: [owner, diagnoser])
        let runB = try await Self.entryRun(id: "beta", configurations: [diagnoser])
        let report = BenchmarkReport.build(from: [runA, runB], allowModified: false, harnessBuild: Self.build)
        try report.write(to: directory)

        let saved = try Self.readReport(in: directory)
        let alpha = try #require(saved.entryRuns.first { $0.entryID == "alpha" })
        let beta = try #require(saved.entryRuns.first { $0.entryID == "beta" })
        let firstLeaf = try #require(alpha.leaves.first { $0.nodeID == "leaf" })
        let secondLeaf = try #require(beta.leaves.first { $0.nodeID == "leaf" })
        let ownerKey = Self.fingerprint(owner)
        let diagnoserKey = Self.fingerprint(diagnoser)
        try #require(Set(firstLeaf.configurationFingerprints) == [ownerKey, diagnoserKey])
        try #require(Set(secondLeaf.configurationFingerprints) == [diagnoserKey])

        let parts = try #require(saved.configurationParts, "The report lists fingerprints but has no configuration parts")
        for (fingerprint, expected) in [(ownerKey, owner), (diagnoserKey, diagnoser)] {
            let actual = try #require(parts[fingerprint], "Missing parts for leaf fingerprint \(fingerprint)")
            #expect(actual.harnessBuild == expected.harnessBuild)
            #expect(try Self.policy(actual) == Self.policy(expected))
            #expect(actual.role == expected.role)
            #expect(actual.model == expected.model)
            #expect(actual.effort == expected.effort)
            #expect(actual.agentRuntimeName == expected.agentRuntimeName)
            #expect(actual.agentRuntimeVersion == expected.agentRuntimeVersion)
            #expect(actual.pipelineVariant == expected.pipelineVariant)
        }
    }

    @Test func aPreIdentityReportDecodesWithoutInventingIdentityOrConfigurationParts() throws {
        let report = try JSONDecoder().decode(BenchmarkReport.self, from: Data(Self.legacyReportJSON.utf8))
        #expect(report.setName == nil)
        #expect(report.configurationParts == nil)
        let entry = try #require(report.entryRuns.first)
        #expect(entry.setEntry == nil)
        #expect(entry.entryID == "entry-1")
        #expect(entry.costs == [.aiCredits: 1.5])
        let leaf = try #require(entry.leaves.first)
        #expect(leaf.configurationFingerprints == ["legacy-fingerprint"])
    }
}

private extension GH_220Tests {
    static let build = HarnessBuild(commit: String(repeating: "a", count: 40), modified: false)
    static let cloneFailure = "Offline fixture has no clone"

    static func fixtureDirectory() throws -> URL {
        let root = ProcessInfo.processInfo.environment["GH220_TEST_SCRATCH"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        let directory = root.appending(path: "GH220-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    static func cleanUp(_ directory: URL) {
        do { try FixtureFolder.remove(directory) }
        catch { Issue.record("Could not remove the benchmark report fixture: \(error)") }
    }

    static func readReport(in directory: URL) throws -> BenchmarkReport {
        try JSONDecoder().decode(BenchmarkReport.self, from: Data(contentsOf: directory.appending(path: "report.json")))
    }

    static func fingerprint(_ parts: RunConfigurationParts) -> String {
        Hashing.sha256(Hashing.canonicalJSON(parts))
    }

    static func policy(_ parts: RunConfigurationParts) throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(parts.effectivePolicyJSON.utf8))
    }

    static func entryRun(id: String, configurations: [RunConfigurationParts]) async throws -> BenchmarkReport.EntryRun {
        let ledger = try Ledger()
        let spec = NodeSpec(id: "leaf", kind: .leaf, title: "Record the configuration", intent: "Compare runs",
                            acceptanceCriteria: ["Report the configuration"])
        var kinds: [EventKind] = [.nodeCreated(spec: spec, ticket: "WORK-1")]
        for (index, parts) in configurations.enumerated() {
            let run = "run-\(index + 1)"
            kinds += [
                .runStarted(run: run, role: parts.role),
                .runConfigurationRecorded(run: run, fingerprint: Self.fingerprint(parts), parts: parts),
                .runFinished(run: run, outcome: "finished"),
            ]
        }
        try await ledger.append(kinds.map { LedgerEvent(node: spec.id, by: .reconciler, kind: $0) })
        let entry = BenchmarkReport.Entry(id: id, title: spec.title, category: .small, budget: 10)
        return BenchmarkReport.EntryRun(entry: entry, runNumber: 1, baseline: .passed,
                                        ledger: await ledger.allRecords(), wallTime: 1)
    }

    struct OfflineReplay: Decomposer, TestAuthor, AgentOSCore.Implementer, GitHubTransport {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            throw AgentFailure("No agent should run when the clone fails")
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("No agent should run when the clone fails")
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("No agent should run when the clone fails")
        }

        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            throw AgentFailure("The report fixture is offline")
        }
    }

    struct InputSet: Encodable, Sendable {
        struct Entry: Encodable, Sendable {
            struct Ticket: Encodable, Sendable {
                let title: String
                let description: String
                let acceptanceCriteria: [String]
            }
            let id: String?
            let repository: String
            let commit: String
            let ticket: Ticket
            let category: String
            let budget = 10
            let blockedBy: [String]
        }
        let name: String
        let entries: [Entry]
    }

    static let inputSet = InputSet(name: "Release qualification tickets", entries: [
        .init(id: nil, repository: "samples/weather-app", commit: String(repeating: "1", count: 40),
              ticket: .init(title: "Show today's weather", description: "Show a forecast on the dashboard.",
                            acceptanceCriteria: ["Show Celsius", "Include a weather icon"]),
              category: "ui", blockedBy: ["journey"]),
        .init(id: "journey", repository: "https://example.invalid/journey.git", commit: String(repeating: "2", count: 40),
              ticket: .init(title: "Add a trip mode", description: "Keep the chosen unit when travelling.",
                            acceptanceCriteria: ["Show Fahrenheit"]),
              category: "small", blockedBy: []),
    ])

    // Frozen report shape from before set identity and fingerprint parts were recorded.
    static let legacyReportJSON = """
        {
          "harnessBuild":{"commit":"abcdef0123456789","modified":false},
          "allowModified":false,
          "entryRuns":[{
            "entryID":"entry-1","title":"Legacy benchmark","category":"small","runNumber":1,
            "baselineResult":"passed","baselinePassed":true,"budget":10,"budgetUnit":"aiCredits",
            "costs":{"aiCredits":1.5},"runsNotCoveredByBudget":[],"overBudget":false,"wallTime":1.25,
            "leaves":[{
              "nodeID":"leaf","ticket":"WORK-1","title":"Legacy leaf","proven":true,
              "completedUnattended":true,"stopReason":"Done","integration":false,
              "costs":{"aiCredits":1.5},"agentRuns":1,"landingAttempts":1,
              "configurationFingerprints":["legacy-fingerprint"]
            }]
          }],
          "categories":[{"category":"small","totals":{"leavesStarted":1,"leavesCompletedUnattended":1,
            "shareCompletedUnattended":1,"costs":{"aiCredits":1.5},"agentRuns":1}}],
          "overall":{"leavesStarted":1,"leavesCompletedUnattended":1,
            "shareCompletedUnattended":1,"costs":{"aiCredits":1.5},"agentRuns":1}
        }
        """
}
