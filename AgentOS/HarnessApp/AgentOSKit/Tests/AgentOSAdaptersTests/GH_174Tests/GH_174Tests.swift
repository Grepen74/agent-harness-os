// Expected API: AgentOSAdapters.BenchmarkReport.build(from:allowModified:harnessBuild:)
// consumes EntryRun snapshots (Entry, runNumber, BaselineResult, [RecordedEvent], wallTime).
// Its Codable result exposes entryRuns, category totals, overall totals and ledger-derived
// leaf outcomes; markdown and write(to:) produce report.md and a decodable report.json.
// The precise nested model signatures are listed in .agentos-report.json.
// No criteria are source-, documentation-, or build-setup-only.
import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_174Tests {
    @Test(arguments: [false, true])
    func entryRowsRetainIdentityBaselineBudgetRealCreditsWallTimeAndBuild(allowModified: Bool) async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.agent("root", run: "breakdown", credits: 1.25, role: .decomposer)
        try await fixture.agent("a", run: "first", credits: 2)
        try await fixture.agent("a", run: "overshoot", credits: 4.5)
        let input = await Self.input(fixture, id: "entry-174", category: .crossCutting,
                                     budget: 5, runNumber: 3, wallTime: 123.75)
        let build = HarnessBuild(commit: "abcdef0123456789", modified: allowModified)

        let report = BenchmarkReport.build(from: [input], allowModified: allowModified, harnessBuild: build)
        let row = try #require(report.entryRuns.first)
        #expect(report.entryRuns.count == 1)
        #expect(report.harnessBuild == build)
        #expect(report.allowModified == allowModified)
        #expect(row.entryID == "entry-174")
        #expect(row.category == .crossCutting)
        #expect(row.runNumber == 3)
        #expect(row.baselineResult == "passed")
        #expect(row.budget == 5)
        #expect(row.aiCredits == 7.75, "The overshooting run must not be capped at the budget.")
        #expect(row.overBudget)
        #expect(row.wallTime == 123.75, "Report the supplied duration, not elapsed time in the test.")
    }

    @Test(arguments: [4.75, 5, 5.25])
    func reachingTheBudgetCountsAsOverBudgetAndOverridesAnUnprovenLeavesStatus(credits: Double) async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.agent("a", run: "build", credits: credits)
        try await fixture.add("a", .flagSet(.needsInput, reason: "Choose an interface."))

        let report = await Self.report(fixture, budget: 5)
        let row = try #require(report.entryRuns.first)
        let leaf = try #require(row.leaves.first)
        #expect(row.overBudget == (credits >= 5))
        #expect(!leaf.proven)
        #expect(!leaf.completedUnattended)
        if credits >= 5 {
            #expect(leaf.stopReason == "over budget")
        } else {
            #expect(leaf.stopReason.contains("Needs input"))
            #expect(leaf.stopReason.contains("Choose an interface."))
        }
    }

    @Test(arguments: [BenchmarkReport.BaselineResult.failed, .setupFailed(reason: "Pinned commit is absent")])
    func failedBaselinesAndSetupFailuresExcludeEveryLeaf(baseline: BenchmarkReport.BaselineResult) async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration"])
        try await fixture.prove("a")
        let input = await Self.input(fixture, baseline: baseline)
        let report = BenchmarkReport.build(from: [input], allowModified: false, harnessBuild: Self.build)
        let row = try #require(report.entryRuns.first)

        switch baseline {
        case .failed: #expect(row.baselineResult == "baseline fails")
        case .setupFailed(let reason): #expect(row.baselineResult == reason)
        case .passed: Issue.record("This test requires an entry that did not start.")
        }
        #expect(row.leaves.isEmpty)
        #expect(report.overall.leavesStarted == 0)
        #expect(report.overall.leavesCompletedUnattended == 0)
        #expect(report.overall.shareCompletedUnattended == nil)
    }

    @Test func everyLedgerLeafCountsIncludingAnIntegrationChildAndANeverScheduledLeaf() async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration", "not-scheduled"])
        try await fixture.add("nested", .nodeCreated(
            spec: Self.spec("nested", parent: "root", kind: .composite), ticket: "T-nested"))
        try await fixture.add("nested", .phaseChanged(to: .split))
        try await fixture.add("nested-leaf", .nodeCreated(
            spec: Self.spec("nested-leaf", parent: "nested"), ticket: "T-nested-leaf"))
        try await fixture.agent("a", run: "build", credits: 1)
        try await fixture.prove("a")

        let report = await Self.report(fixture)
        let leaves = try #require(report.entryRuns.first).leaves
        #expect(Set(leaves.map(\.nodeID)) == ["a", "integration", "not-scheduled", "nested-leaf"])
        #expect(leaves.first { $0.nodeID == "integration" }?.integration == true)
        #expect(leaves.first { $0.nodeID == "not-scheduled" }?.agentRuns == 0)
        #expect(report.overall.leavesStarted == 4)
        #expect(report.overall.leavesCompletedUnattended == 1)
    }

    @Test func aRequirementBuiltAsOneLeafCountsOnce() async throws {
        let fixture = try await Self.fixture(leaves: [])
        try await fixture.add("root", .becameLeaf(touches: ["Engine"]))
        try await fixture.agent("root", run: "implementation", credits: 2)
        try await fixture.prove("root")

        let report = await Self.report(fixture)
        let leaves = try #require(report.entryRuns.first).leaves
        #expect(leaves.count == 1)
        #expect(leaves.first?.nodeID == "root")
        #expect(leaves.first?.ticket == "REQ-174")
        #expect(leaves.first?.completedUnattended == true)
        #expect(report.overall.leavesStarted == 1)
    }

    @Test func aBreakdownThatNeverProducesLeavesCountsTheRequirementAsOneIncompleteLeaf() async throws {
        let fixture = try await Self.fixture(leaves: [])
        try await fixture.agent("root", run: "breakdown", credits: 1, role: .decomposer)
        try await fixture.add("root", .flagSet(.needsInput, reason: "Which storage contract?"))

        let report = await Self.report(fixture)
        let leaves = try #require(report.entryRuns.first).leaves
        #expect(leaves.count == 1)
        let leaf = try #require(leaves.first)
        #expect(leaf.nodeID == "root")
        #expect(leaf.ticket == "REQ-174")
        #expect(leaf.title == "Benchmark requirement")
        #expect(!leaf.proven)
        #expect(!leaf.completedUnattended)
        #expect(leaf.stopReason.contains("Which storage contract?"))
        #expect(leaf.aiCredits == 1)
        #expect(leaf.agentRuns == 1)
        #expect(report.overall.leavesStarted == 1)
        #expect(report.overall.shareCompletedUnattended == 0)
    }

    @Test(arguments: [Flag.needsInput, .escalated, .blocked])
    func anUnfinishedLeafReportsWorkingStateStatusAndItsFlagReason(flag: Flag) async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        let reason = "Resolve contract on T-dependency, then add harness:retry."
        try await fixture.add("a", .phaseChanged(to: .building), .flagSet(flag, reason: reason))
        let state = await fixture.ledger.workingState()
        let node = try #require(state.nodes["a"])

        let report = await Self.report(fixture)
        let leaf = try #require(report.entryRuns.first?.leaves.first)
        #expect(leaf.ticket == "T-a")
        #expect(leaf.title == "Leaf a")
        #expect(!leaf.proven)
        #expect(!leaf.completedUnattended)
        #expect(leaf.stopReason.contains(state.status(of: node)))
        #expect(leaf.stopReason.contains(reason))
    }

    @Test func anUnflaggedLeafUsesWorkingStateStatus() async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.add("a", .phaseChanged(to: .landing))
        let state = await fixture.ledger.workingState()
        let node = try #require(state.nodes["a"])
        let report = await Self.report(fixture)

        #expect(report.entryRuns.first?.leaves.first?.stopReason == state.status(of: node))
    }

    @Test func leafMetricsKeepAllAgentRolesCostsAndTheirRecordedConfigurationFingerprints() async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration"])
        try await fixture.agent("root", run: "decompose", credits: 8, role: .decomposer, fingerprint: "parent-only")
        try await fixture.agent("a", run: "author", credits: 0.5, role: .testAuthor, fingerprint: "config-a")
        try await fixture.agent("a", run: "failed-build", credits: 1.25, fingerprint: "config-a")
        try await fixture.agent("a", run: "diagnose", credits: 0.25, role: .diagnoser, fingerprint: "config-b")
        try await fixture.agent("a", run: "legacy-build", credits: nil)
        try await fixture.agent("integration", run: "other", credits: 3, fingerprint: "other-leaf")
        try await fixture.add("a", .runStarted(run: "local-check", role: .verifier),
                              .runFinished(run: "local-check", outcome: "passed"))
        try await fixture.add("a", .attemptsReset)

        let report = await Self.report(fixture)
        let leaf = try #require(report.entryRuns.first?.leaves.first { $0.nodeID == "a" })
        #expect(leaf.aiCredits == 2)
        #expect(leaf.agentRuns == 4, "Local verifier checks aren't agent invocations; uncosted agents still count.")
        #expect(Set(leaf.configurationFingerprints) == ["config-a", "config-b"])
        #expect(!leaf.integration)
    }

    @Test func eachSingleLandingCheckAndEachBatchMembershipCountsWithoutCountingPrechecksOrEvidenceTwice() async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration", "unrelated"])
        try await fixture.check("a", name: "acceptance tests on branch", run: "precheck", passed: true)
        try await fixture.check("a", name: "all tests on latest agentos/REQ-174 (landing)", run: "single-1", passed: false)
        try await fixture.check("a", name: "all tests on latest agentos/REQ-174 (landing)", run: "single-2", passed: true)
        try await fixture.add("a", .passingCheckRecorded(kind: .landingCheck, mainCommit: "base"))
        try await fixture.batch(name: "Landing batch first", run: "batch-1",
                                nodes: ["a", "integration"], passed: false)
        try await fixture.batch(name: "Landing batch first", run: "batch-1",
                                nodes: ["a", "integration"], passed: true)
        try await fixture.check("a", name: "Landing batch first", run: "batch-1", passed: true)
        try await fixture.check("integration", name: "Landing batch first", run: "batch-1", passed: true)
        try await fixture.batch(name: "Landing batch other", run: "batch-2", nodes: ["integration"], passed: true)

        let report = await Self.report(fixture)
        let leaves = try #require(report.entryRuns.first).leaves
        #expect(leaves.first { $0.nodeID == "a" }?.landingAttempts == 4)
        #expect(leaves.first { $0.nodeID == "integration" }?.landingAttempts == 3)
        #expect(leaves.first { $0.nodeID == "unrelated" }?.landingAttempts == 0)
    }

    @Test func completionUsesEntryWideCreditsAtProofNotLeafCreditsOrTheFinalTotal() async throws {
        let fixture = try await Self.fixture(leaves: ["early", "at-limit", "late"])
        try await fixture.agent("root", run: "breakdown", credits: 3, role: .decomposer)
        try await fixture.agent("early", run: "build-early", credits: 1)
        try await fixture.prove("early")
        try await fixture.agent("root", run: "more-breakdown", credits: 1, role: .decomposer)
        try await fixture.prove("at-limit")
        try await fixture.agent("late", run: "overshooting-build", credits: 2)
        try await fixture.prove("late")

        let report = await Self.report(fixture, budget: 5)
        let row = try #require(report.entryRuns.first)
        #expect(row.aiCredits == 7)
        #expect(row.overBudget)
        #expect(row.leaves.first { $0.nodeID == "early" }?.completedUnattended == true)
        #expect(row.leaves.first { $0.nodeID == "at-limit" }?.completedUnattended == false)
        #expect(row.leaves.first { $0.nodeID == "late" }?.completedUnattended == false)
        #expect(row.leaves.allSatisfy { $0.proven })
        #expect(row.leaves.allSatisfy { $0.stopReason == "Done" })
        #expect(report.overall.leavesCompletedUnattended == 1)
    }

    @Test(arguments: ["question", "needs input", "needs human", "catch-up needs human", "safe stop", "non-infrastructure escalation"])
    func aHistoricalStopForAPersonDisqualifiesAnOtherwiseProvenLeaf(stop: String) async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        switch stop {
        case "question":
            try await fixture.add("a", .questionsRaised(role: .implementer, questions: ["Which API?"]))
            try await fixture.add("a", by: .human("operator"),
                                  .questionsAnswered(Clarification(questions: ["Which API?"], answer: "Use v2.")))
        case "needs input":
            try await fixture.add("a", .flagSet(.needsInput, reason: "Choose a contract."))
            try await fixture.add("a", by: .human("operator"), .flagCleared(.needsInput))
        case "safe stop":
            try await fixture.add(nil, .safeStopChanged(reason: "Harness needs attention."))
            try await fixture.add(nil, .safeStopChanged(reason: nil))
        case "catch-up needs human":
            try await fixture.add("a", .catchUpConflicted(main: "main-tip", files: ["Engine.swift"], tickets: []))
            try await fixture.add("a", by: .human("operator"),
                                  .catchUpSucceeded(main: "main-tip", newAgentOSMainTip: "resolved", method: .manual))
        default:
            try await fixture.agent("a", run: "failed", credits: 0.25, outcome: "own mistake")
            try await fixture.add("a", .flagSet(.escalated, reason: "Resolve repeated failures."))
            let clearer: Participant = stop == "needs human" ? .human("operator") : .reconciler
            try await fixture.add("a", by: clearer, .flagCleared(.escalated))
        }
        try await fixture.prove("a")

        let report = await Self.report(fixture)
        let leaf = try #require(report.entryRuns.first?.leaves.first)
        #expect(leaf.proven)
        #expect(!leaf.completedUnattended, "Clearing current flags must not erase a historical human stop.")
        #expect(leaf.stopReason == "Done")
    }

    @Test(arguments: ["runner crash", "landing infrastructure problem", "unreliable tests", "workspace problem: busy index"])
    func infrastructureEscalationsClearedByTheReconcilerDoNotDisqualifyCompletion(outcome: String) async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.agent("a", run: "retryable", credits: 0.25, outcome: outcome)
        try await fixture.add("a", .flagSet(.escalated, reason: "It is tried again by itself."))
        try await fixture.add("a", by: .reconciler, .flagCleared(.escalated))
        try await fixture.agent("a", run: "recovered", credits: 0.5)
        try await fixture.prove("a")

        let report = await Self.report(fixture)
        #expect(report.entryRuns.first?.leaves.first?.completedUnattended == true)
    }

    @Test func anInfrastructureEscalationClearedByAPersonStillDisqualifiesCompletion() async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.agent("a", run: "failed", credits: 0.25, outcome: "runner crash")
        try await fixture.add("a", .flagSet(.escalated, reason: "Runner retries exhausted; add harness:retry."))
        try await fixture.add("a", by: .human("operator"), .flagCleared(.escalated))
        try await fixture.prove("a")

        let report = await Self.report(fixture)
        #expect(report.entryRuns.first?.leaves.first?.completedUnattended == false)
    }

    @Test func designedGateAndReviewApprovalsAndQuietLandingRerunsDoNotCountAsHumanStops() async throws {
        let fixture = try await Self.fixture(leaves: ["a"])
        try await fixture.add("root", by: .human("benchmark"), .gateOpened(.breakdown), .gateOpened(.build))
        try await fixture.agent("a", run: "build", credits: 0.5)
        try await fixture.add("a", .humanReviewRequested(commit: "candidate"))
        try await fixture.add("a", by: .human("benchmark"), .humanReviewApproved(commit: "candidate"))
        try await fixture.add("a", .landingRerunRequested(run: "build"))
        try await fixture.batch(name: "Landing batch quiet", run: "quiet", nodes: ["a"], passed: false)
        try await fixture.batch(name: "Landing batch quiet", run: "quiet", nodes: ["a"], passed: true)
        try await fixture.prove("a")

        let report = await Self.report(fixture)
        #expect(report.entryRuns.first?.leaves.first?.completedUnattended == true)
    }

    @Test func stopsOnAnotherLeafAndSafeStopsAfterProofDoNotDisqualifyACompletedLeaf() async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration"])
        try await fixture.add("integration", .flagSet(.needsInput, reason: "Which visual contract?"))
        try await fixture.prove("a")
        try await fixture.add(nil, .safeStopChanged(reason: "Stop while integration still needs a person."))
        let report = await Self.report(fixture)
        let leaves = try #require(report.entryRuns.first).leaves

        #expect(leaves.first { $0.nodeID == "a" }?.completedUnattended == true)
        #expect(leaves.first { $0.nodeID == "integration" }?.completedUnattended == false)
    }

    @Test func categoryAndOverallTotalsIncludeEveryEntryRunAndWorkOutsideLeaves() async throws {
        let inputs = try await Self.aggregateInputs()
        let report = BenchmarkReport.build(from: inputs, allowModified: false, harnessBuild: Self.build)
        #expect(report.entryRuns.count == 5, "Repeated runs of one entry must not be collapsed.")
        for (category, started, completed, credits, runs) in [
            (BenchmarkReport.Category.small, 4, 2, 9.0, 6),
            (.crossCutting, 1, 0, 5.0, 1),
            (.ui, 1, 1, 2.0, 1),
            (.harnessCore, 0, 0, 0.0, 0),
        ] {
            let totals = try #require(report.categories.first { $0.category == category }).totals
            #expect(totals.leavesStarted == started)
            #expect(totals.leavesCompletedUnattended == completed)
            #expect(totals.aiCredits == credits)
            #expect(totals.agentRuns == runs)
            #expect(totals.shareCompletedUnattended == (started == 0 ? nil : Double(completed) / Double(started)))
        }
        #expect(report.overall.leavesStarted == 6)
        #expect(report.overall.leavesCompletedUnattended == 3)
        #expect(report.overall.shareCompletedUnattended == 0.5)
        #expect(report.overall.aiCredits == 16)
        #expect(report.overall.agentRuns == 8)
    }

    @Test func jsonFilesReadBackWithTheSameFiguresAndMarkdownContainsSummaryAndEntryLeafTables() async throws {
        let inputs = try await Self.aggregateInputs()
        let report = BenchmarkReport.build(from: inputs, allowModified: true, harnessBuild: Self.build)
        let directory = Self.outputDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try report.write(to: directory)

        let data = try Data(contentsOf: directory.appending(path: "report.json"))
        let decoded = try JSONDecoder().decode(BenchmarkReport.self, from: data)
        let originalJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? NSDictionary
        let restoredJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary
        #expect(originalJSON == restoredJSON, "Compare parsed JSON, never key order.")
        #expect(decoded.overall.aiCredits == 16)
        #expect(decoded.overall.leavesStarted == 6)
        #expect(decoded.overall.leavesCompletedUnattended == 3)
        #expect(decoded.overall.agentRuns == 8)
        #expect(decoded.overall.shareCompletedUnattended == 0.5)
        #expect(decoded.harnessBuild == report.harnessBuild)
        #expect(decoded.allowModified)
        #expect(decoded.entryRuns.count == report.entryRuns.count)
        #expect(decoded.entryRuns.map(\.wallTime) == inputs.map(\.wallTime))
        let decodedLeaf = try #require(decoded.entryRuns.first?.leaves.first { $0.nodeID == "a" })
        #expect(decodedLeaf.completedUnattended)
        #expect(decodedLeaf.landingAttempts == 1)
        #expect(decodedLeaf.configurationFingerprints.contains("report-config"))
        for (original, restored) in zip(report.entryRuns, decoded.entryRuns) {
            #expect(restored.entryID == original.entryID)
            #expect(restored.title == original.title)
            #expect(restored.category == original.category)
            #expect(restored.runNumber == original.runNumber)
            #expect(restored.baselineResult == original.baselineResult)
            #expect(restored.budget == original.budget)
            #expect(restored.aiCredits == original.aiCredits)
            #expect(restored.overBudget == original.overBudget)
            #expect(restored.leaves.count == original.leaves.count)
            for (leaf, reloaded) in zip(original.leaves, restored.leaves) {
                #expect(reloaded.nodeID == leaf.nodeID)
                #expect(reloaded.ticket == leaf.ticket)
                #expect(reloaded.title == leaf.title)
                #expect(reloaded.proven == leaf.proven)
                #expect(reloaded.completedUnattended == leaf.completedUnattended)
                #expect(reloaded.stopReason == leaf.stopReason)
                #expect(reloaded.integration == leaf.integration)
                #expect(reloaded.aiCredits == leaf.aiCredits)
                #expect(reloaded.agentRuns == leaf.agentRuns)
                #expect(reloaded.landingAttempts == leaf.landingAttempts)
                #expect(reloaded.configurationFingerprints == leaf.configurationFingerprints)
            }
        }
        #expect(decoded.categories.count == report.categories.count)
        for category in report.categories {
            let restored = try #require(decoded.categories.first { $0.category == category.category }).totals
            #expect(restored.leavesStarted == category.totals.leavesStarted)
            #expect(restored.leavesCompletedUnattended == category.totals.leavesCompletedUnattended)
            #expect(restored.shareCompletedUnattended == category.totals.shareCompletedUnattended)
            #expect(restored.aiCredits == category.totals.aiCredits)
            #expect(restored.agentRuns == category.totals.agentRuns)
        }

        let markdown = try String(contentsOf: directory.appending(path: "report.md"), encoding: .utf8)
        #expect(markdown == report.markdown)
        #expect(markdown.contains(Self.build.summary))
        #expect(markdown.contains("--allow-modified"))
        let tables = Self.markdownTables(markdown)
        var summaryTables: Set<Int> = []
        for label in ["small", "cross-cutting", "ui", "harness-core", "overall"] {
            let pattern = "(?i)(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: label) + "(?![a-z0-9])"
            let index = try #require(tables.firstIndex {
                $0.range(of: pattern, options: .regularExpression) != nil
            }, "Missing summary table: \(label)")
            summaryTables.insert(index)
        }
        #expect(summaryTables.count == 5, "Each category and overall must have its own table.")
        for input in inputs {
            #expect(tables.contains {
                $0.contains(input.entry.id) && $0.contains(String(input.runNumber))
            }, "Each entry run needs a table, including its run number.")
        }
        #expect(tables.contains { $0.contains("T-a") && $0.contains("Leaf a") && $0.contains("Done") })
        #expect(tables.contains { $0.contains("T-integration") && $0.contains("Leaf integration") })
        #expect(tables.contains { $0.contains("baseline fails") })
        #expect(tables.contains { $0.contains("report-config") })
        let overall = try #require(tables.first { $0.lowercased().contains("overall") })
        for value in [6, 3, 16, 8] {
            let pattern = "(?<![0-9.])\(value)(?:\\.0+)?(?![0-9.])"
            #expect(overall.range(of: pattern, options: .regularExpression) != nil)
        }
        #expect(overall.range(of: #"50(?:\.0+)?\s*%|0\.5\b"#, options: .regularExpression) != nil)
    }

    @Test func ledgerAndMarkdownFixturesExerciseExistingAPIsRatherThanInventingTheirOwnOutcomes() async throws {
        let fixture = try await Self.fixture(leaves: ["a", "integration"])
        try await fixture.agent("a", run: "known", credits: 1.5, fingerprint: "known-config")
        try await fixture.prove("a")
        let state = await fixture.ledger.workingState()
        let node = try #require(state.nodes["a"])
        #expect(await fixture.ledger.verifyChain().isIntact)
        #expect(node.recordedAICredits == 1.5)
        #expect(node.runsWithoutRecordedCost == 0)
        #expect(node.phase == .proven)
        #expect(state.status(of: node) == "Done")
        #expect(state.nodes["integration"]?.spec.integration == true)
        #expect(state.runConfigurations["known"]?.fingerprint == "known-config")
        let tables = Self.markdownTables("# small\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n# overall\n\n| C |\n| --- |\n| 3 |")
        #expect(tables.count == 2)
        #expect(tables.first?.contains("small") == true)
        #expect(tables.last?.contains("overall") == true)
    }
}
