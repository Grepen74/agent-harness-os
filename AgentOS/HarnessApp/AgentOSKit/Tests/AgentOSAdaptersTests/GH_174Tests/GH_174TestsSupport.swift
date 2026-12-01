import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

extension GH_174Tests {
    static var build: HarnessBuild { HarnessBuild(commit: "abcdef0123456789", modified: false) }

    struct Fixture {
        let ledger: Ledger

        func add(_ node: NodeID?, by: Participant = .reconciler, _ kinds: EventKind...) async throws {
            try await ledger.append(kinds.map {
                LedgerEvent(node: node, by: by, kind: $0, at: Date(timeIntervalSince1970: 1_000))
            })
        }

        func agent(
            _ node: NodeID?, run: RunID, credits: Double?, role: AgentRole = .implementer,
            fingerprint: String? = nil, outcome: String = "finished"
        ) async throws {
            if node == nil {
                try await add(nil, .previewStarted(ticket: "PREVIEW-174", node: "unadopted-node", run: run))
            } else {
                try await add(node, .runStarted(run: run, role: role))
            }
            if let fingerprint {
                let parts = RunConfigurationParts(
                    harnessBuild: GH_174Tests.build, effectivePolicyJSON: "{}", role: role,
                    model: "test-model", effort: "high", agentRuntimeName: "copilot",
                    agentRuntimeVersion: "1.0.117", pipelineVariant: "relay")
                try await add(node, .runConfigurationRecorded(run: run, fingerprint: fingerprint, parts: parts))
            }
            if let credits { try await add(node, .agentCreditsRecorded(run: run, credits: credits)) }
            if node == nil {
                try await add(nil, .previewFinished(ticket: "PREVIEW-174", run: run, outcome: outcome))
            } else {
                try await add(node, .runFinished(run: run, outcome: outcome))
            }
        }

        func prove(_ node: NodeID) async throws {
            try await add(node, .landed(commit: "landed-\(node)"), .phaseChanged(to: .proven))
        }

        func check(_ node: NodeID, name: String, run: RunID, passed: Bool) async throws {
            let state = await ledger.workingState()
            let spec = try #require(state.nodes[node]).spec
            let evidence = Evidence(
                check: name, passed: passed, summary: passed ? "passed" : "failed",
                specHash: spec.specHash, builtBy: "builder-\(node)", checkedBy: run,
                artifactPath: "\(run).log", artifactSHA256: "test-log-hash", commit: "candidate")
            try await add(node, by: .agent(run: run, role: .verifier), .evidenceRecorded(evidence))
        }

        func batch(name: String, run: RunID, nodes: [NodeID], passed: Bool) async throws {
            try await add(nil, .landingBatchChecked(LandingBatchCheck(
                name: name, branch: "agentos/REQ-174", nodes: nodes, candidateCommit: "candidate",
                passed: passed, run: run)))
        }
    }

    static func spec(_ id: NodeID, parent: NodeID? = nil, kind: NodeKind = .leaf) -> NodeSpec {
        NodeSpec(id: id, parent: parent, kind: kind,
                 title: id == "root" ? "Benchmark requirement" : "Leaf \(id)",
                 intent: "Measure ledger-derived benchmark outcomes", acceptanceCriteria: ["Observable outcome"],
                 integration: id == "integration")
    }

    static func fixture(leaves: [NodeID]) async throws -> Fixture {
        let fixture = Fixture(ledger: try Ledger())
        try await fixture.add("root", .nodeCreated(spec: Self.spec("root", kind: .composite), ticket: "REQ-174"))
        if !leaves.isEmpty {
            try await fixture.add("root", .phaseChanged(to: .split))
            for id in leaves {
                try await fixture.add(id, .nodeCreated(spec: Self.spec(id, parent: "root"), ticket: "T-\(id)"))
            }
        }
        return fixture
    }

    static func input(
        _ fixture: Fixture, id: String = "entry-174", category: BenchmarkReport.Category = .small,
        budget: Double = 100, runNumber: Int = 1, baseline: BenchmarkReport.BaselineResult = .passed,
        wallTime: TimeInterval = 17.25
    ) async -> BenchmarkReport.EntryRun {
        BenchmarkReport.EntryRun(
            entry: BenchmarkReport.Entry(id: id, title: "Benchmark requirement", category: category, budget: budget),
            runNumber: runNumber, baseline: baseline, ledger: await fixture.ledger.allRecords(), wallTime: wallTime)
    }

    static func report(_ fixture: Fixture, budget: Double = 100) async -> BenchmarkReport {
        BenchmarkReport.build(from: [await Self.input(fixture, budget: budget)],
                              allowModified: false, harnessBuild: Self.build)
    }

    static func aggregateInputs() async throws -> [BenchmarkReport.EntryRun] {
        let small = try await Self.fixture(leaves: ["a", "integration"])
        try await small.agent("root", run: "decomposer", credits: 2, role: .decomposer)
        try await small.agent("a", run: "builder", credits: 1, fingerprint: "report-config")
        try await small.batch(name: "Landing batch report", run: "report-check", nodes: ["a"], passed: true)
        try await small.prove("a")
        try await small.agent(nil, run: "unadopted-preview", credits: 1.5, role: .decomposer)
        let cross = try await Self.fixture(leaves: [])
        try await cross.agent("root", run: "no-leaves", credits: 5, role: .decomposer)
        let ui = try await Self.fixture(leaves: [])
        try await ui.add("root", .becameLeaf(touches: ["Views"]))
        try await ui.agent("root", run: "ui-builder", credits: 2)
        try await ui.prove("root")
        let failed = try await Self.fixture(leaves: ["not-started"])
        return [
            await Self.input(small, id: "small-entry", runNumber: 1, wallTime: 11.25),
            await Self.input(small, id: "small-entry", runNumber: 2, wallTime: 22.5),
            await Self.input(cross, id: "cross-entry", category: .crossCutting, wallTime: 33.75),
            await Self.input(ui, id: "ui-entry", category: .ui, wallTime: 44),
            await Self.input(failed, id: "core-entry", category: .harnessCore, baseline: .failed, wallTime: 55),
        ]
    }

    static func outputDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "GH_174Tests-\(UUID().uuidString)")
    }

    static func markdownTables(_ markdown: String) -> [String] {
        var context = ""
        var lines: [String] = []
        var tables: [String] = []
        for line in markdown.components(separatedBy: .newlines) + [""] {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                lines.append(line)
            } else {
                if lines.contains(where: {
                    $0.contains("|") && $0.contains("-") && $0.allSatisfy { "|:- \t".contains($0) }
                }) {
                    tables.append(context + "\n" + lines.joined(separator: "\n"))
                    context = ""
                }
                lines = []
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { context += "\n" + line }
            }
        }
        return tables
    }
}
