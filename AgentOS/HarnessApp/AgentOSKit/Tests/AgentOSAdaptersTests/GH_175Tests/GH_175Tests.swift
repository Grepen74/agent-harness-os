// Expected API: AgentOSAdapters.BenchmarkRunner.run(arguments:) drives the same replay as `agentos bench`,
// accepts an injected AgentTeam and isolated BenchmarkEnvironment, and returns a Codable BenchmarkReport.
// Report entry runs expose their clone/storage URLs so callers can inspect their persisted ledger and tracker.
// WorkingState exposes benchmarkSession and benchmarkApprovals, replayed from the ledger, for auditing.
// Criterion 6 (README contents) is documentation-only; command-to-runner wiring is reviewed in the diff.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_175Tests {
    @Test func repeatedEntriesUseFreshPinnedClonesAndWaitForTheirBlockers() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        let entries = [
            fixture.entry("dependent", blockedBy: ["first"]),
            fixture.entry("first"),
        ]
        let report = try await fixture.replay(entries, runs: 2)
        #expect(report.entries.count == 4)
        #expect(Set(report.entries.compactMap(\.repository)).count == 4)
        #expect(Set(report.entries.compactMap(\.storage)).count == 4)
        for id in ["first", "dependent"] {
            #expect(report.entries.filter { $0.entryID == id }.count == 2)
            #expect(Set(report.entries.filter { $0.entryID == id }.map(\.runIndex)).count == 2)
        }
        for run in report.entries {
            let repo = try #require(run.repository)
            let storage = try #require(run.storage)
            #expect(Self.isInside(repo, fixture.output))
            #expect(Self.isInside(storage, fixture.output))
            #expect(try await GH175Fixture.git(["rev-parse", "main"], in: repo) == fixture.pinned)
            #expect(try await GH175Fixture.git(["show", "main:version.txt"], in: repo) == "pinned")
            #expect(!FileManager.default.fileExists(atPath: repo.appending(path: "personal.txt").path))
            #expect(FileManager.default.fileExists(atPath: storage.appending(path: "ledger.jsonl").path))
            #expect(FileManager.default.fileExists(atPath: storage.appending(path: "tracker.json").path))
            #expect(FileManager.default.fileExists(atPath: storage.appending(path: "artifacts").path))
            #expect(FileManager.default.fileExists(atPath: storage.appending(path: "worktrees").path))
            let records = try await Self.records(run)
            let baselinePosition = try #require(
                records.firstIndex {
                    if case .baselineChecked(let baseline) = $0.event.kind {
                        return baseline.passed && baseline.commit == fixture.pinned
                    }
                    return false
                })
            let startPosition = try #require(
                records.firstIndex {
                    if case .runStarted = $0.event.kind { return true }
                    return false
                })
            #expect(baselinePosition < startPosition)
            try Self.expectDrained(records)
        }
        let starts = await fixture.agents.entryStarts
        #expect(starts.count == 4)
        for start in starts where start.title == "dependent" {
            #expect(
                start.previouslyProvenTitles.contains("first"),
                "A blocker must have finished, not merely have been scheduled")
        }
        #expect(
            await fixture.agents.overlappingEntries.isEmpty,
            "The next entry run must wait for the preceding entry's unfinished agent runs")
    }

    @Test func replayLeavesSourceUntouchedAndOverridesRemoteTrackerAndPublishing() async throws {
        let fixture = try await GH175Fixture(remoteTracker: true)
        defer { fixture.cleanUp() }
        let before = try await fixture.sourceSnapshot()
        let report = try await fixture.replay([fixture.entry("isolated")], publishing: true)
        let run = try #require(report.entries.first)
        let storage = try #require(run.storage)
        let tickets = try FileTicketStore(fileURL: storage.appending(path: "tracker.json")).load()
        #expect(tickets.contains { $0.title == "isolated" })
        #expect(try await fixture.sourceSnapshot() == before)
        #expect(await fixture.environmentSpy.remoteRequests == 0)
        #expect(await fixture.environmentSpy.forbiddenGit.isEmpty)
        let sourceCommands = await fixture.environmentSpy.sourceCommands
        #expect(!sourceCommands.isEmpty, "The source must actually have been cloned")
        #expect(
            sourceCommands.allSatisfy { $0.contains("clone") },
            "Do not scan, fetch, or otherwise read the source repository directly")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: fixture.personalStorage.path).isEmpty)
        let records = try await Self.records(run)
        #expect(
            !records.contains {
                switch $0.event.kind {
                case .requirementPushed, .requirementPullRequestOpened, .requirementPublicationStarted: true
                default: false
                }
            })
        let configurations = Self.configurations(records)
        try #require(!configurations.isEmpty)
        for parts in configurations {
            let policy = try #require(
                JSONSerialization.jsonObject(with: Data(parts.effectivePolicyJSON.utf8)) as? [String: Any])
            let denied = try #require(policy["deniedTools"] as? [String])
            #expect(denied.contains("git push"))
            #expect(denied.contains("git fetch"))
        }
    }

    @Test func aFailingPinnedBaselineCreatesNoTicketOrAgentRunAndDoesNotStopOtherEntries()
        async throws
    {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        let report = try await fixture.replay([
            fixture.entry("bad-baseline", commit: fixture.failingBaseline),
            fixture.entry("healthy"),
        ])
        let failed = try #require(report.entries.first { $0.entryID == "bad-baseline" })
        #expect(failed.baselinePassed == false)
        #expect(failed.reason?.lowercased() == "baseline fails")
        #expect(failed.leaves.isEmpty)
        let records = try await Self.records(failed)
        #expect(
            records.contains {
                if case .baselineChecked(let baseline) = $0.event.kind {
                    return !baseline.passed && baseline.commit == fixture.failingBaseline
                }
                return false
            })
        #expect(
            !records.contains {
                switch $0.event.kind {
                case .nodeCreated, .runStarted: true
                default: false
                }
            })
        let storage = try #require(failed.storage)
        #expect(try FileTicketStore(fileURL: storage.appending(path: "tracker.json")).load().isEmpty)
        #expect(!(await fixture.agents.entryStarts).contains { $0.title == "bad-baseline" })
        let healthy = try #require(report.entries.first { $0.entryID == "healthy" })
        #expect(healthy.leaves.contains { $0.completedUnattended })
    }

    @Test func setupFailuresHaveReasonsAndDoNotPreventIndependentEntriesFromRunning() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        let report = try await fixture.replay([
            fixture.entry("clone-failure", repository: fixture.root.appending(path: "missing-repo").path),
            fixture.entry("missing-commit", commit: String(repeating: "f", count: 40)),
            fixture.entry("readiness-blocked", commit: fixture.blockedCommit),
            fixture.entry("healthy"),
        ])
        for id in ["clone-failure", "missing-commit", "readiness-blocked"] {
            let run = try #require(report.entries.first { $0.entryID == id })
            #expect(run.leaves.isEmpty)
            let reason = try #require(run.reason)
            #expect(!reason.isEmpty)
            switch id {
            case "clone-failure": #expect(reason.localizedCaseInsensitiveContains("clone"))
            case "missing-commit":
                #expect(reason.localizedCaseInsensitiveContains("commit"))
                #expect(reason.contains(String(repeating: "f", count: 8)))
            default:
                #expect(
                    reason.localizedCaseInsensitiveContains("leafTests")
                        || reason.localizedCaseInsensitiveContains("acceptance tests"))
            }
            if run.storage != nil {
                let records = try await Self.records(run)
                #expect(
                    !records.contains {
                        switch $0.event.kind {
                        case .nodeCreated, .runStarted: true
                        default: false
                        }
                    })
            }
        }
        #expect(await fixture.agents.entryStarts.map(\.title) == ["healthy"])
        #expect(
            report.entries.first { $0.entryID == "healthy" }?.leaves.contains {
                $0.completedUnattended
            } == true)
    }

    @Test func designedGatesAreOpenedOnTheStartersBehalfWithoutOtherLabelsOrComments() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        let report = try await fixture.replay([fixture.entry("gates")], humanReview: true)
        let run = try #require(report.entries.first)
        #expect(run.leaves.contains { $0.proven && $0.completedUnattended })
        let storage = try #require(run.storage)
        let tickets = try FileTicketStore(fileURL: storage.appending(path: "tracker.json")).load()
        let root = try #require(tickets.first { $0.parentKey == nil })
        #expect(root.createdBy == .human(GH175Fixture.login))
        #expect(root.title == "gates")
        #expect(root.description == "Replay gates")
        #expect(root.acceptanceCriteria == ["The value is updated"])
        for ticket in tickets {
            #expect(
                ticket.labels.filter { $0.setBy == .human(GH175Fixture.login) }
                    .allSatisfy { ["harness:breakdown", "harness:build", "harness:go"].contains($0.name) })
            #expect(!ticket.comments.contains { $0.author == .human(GH175Fixture.login) })
        }
        let records = try await Self.records(run)
        #expect(
            records.contains {
                if case .gateOpened(.breakdown) = $0.event.kind { return true }
                return false
            })
        #expect(
            records.contains {
                if case .gateOpened(.build) = $0.event.kind { return true }
                return false
            })
        #expect(
            records.contains {
                if case .humanReviewRequested = $0.event.kind { return true }
                return false
            })
        #expect(
            records.contains {
                if case .humanReviewApproved = $0.event.kind { return true }
                return false
            })
        let ledger = try Ledger(store: FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")))
        let state = await ledger.workingState()
        let context = try #require(state.benchmarkSession)
        #expect(context.startedBy == GH175Fixture.login)
        #expect(context.aiCreditBudget == 100)
        #expect(context.pipelineVariant == "relay")
        #expect(context.harnessBuild == GH175Fixture.build)
        let gates: [AgentOSCore.BenchmarkGate] = [.breakdown, .build, .humanReview]
        for gate in gates {
            #expect(
                state.benchmarkApprovals.contains {
                    $0.gate == gate && $0.startedBy == GH175Fixture.login
                }, "Designed gates must have a persisted benchmark approval, not an indistinguishable human approval")
        }
        try Self.expectDrained(records)
    }

    @Test func aTwoEntryReplayWritesReportsForUnattendedAndNeedsInputLeaves() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        await fixture.agents.askQuestion(for: "question")
        let report = try await fixture.replay([fixture.entry("completed"), fixture.entry("question")])
        #expect(report.entries.count == 2)
        let good = try #require(report.entries.first { $0.entryID == "completed" })
        let completed = try #require(good.leaves.first)
        #expect(completed.proven)
        #expect(completed.completedUnattended)
        #expect(!good.overBudget)
        let waiting = try #require(report.entries.first { $0.entryID == "question" })
        let leaf = try #require(waiting.leaves.first)
        #expect(!leaf.proven)
        #expect(!leaf.completedUnattended)
        #expect(leaf.reason == "Needs input")
        let records = try await Self.records(waiting)
        #expect(
            records.contains {
                if case .questionsRaised = $0.event.kind { return true }
                return false
            })
        #expect(
            !records.contains {
                if case .questionsAnswered = $0.event.kind { return true }
                return false
            })
        try Self.expectDrained(records)
        #expect(report.overall.leavesStarted == 2)
        #expect(report.overall.completedUnattended == 1)
        #expect(report.overall.completedUnattendedShare == 0.5)
        try Self.expectWrittenReports(
            report, in: fixture.output, containing: ["completed", "question", "Needs input"])
    }

    @Test func anOvershootingRunIsDrainedAndReportedAtItsRealCostWithoutStartingMoreWork()
        async throws
    {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        await fixture.agents.charge(3.25, whenAuthoring: "over-budget")
        let report = try await fixture.replay([
            fixture.entry("over-budget", budget: 2),
            fixture.entry("healthy"),
        ])
        let run = try #require(report.entries.first { $0.entryID == "over-budget" })
        #expect(run.overBudget)
        #expect(run.aiCredits == 3.25)
        let leaf = try #require(run.leaves.first)
        #expect(!leaf.proven)
        #expect(!leaf.completedUnattended)
        let records = try await Self.records(run)
        let storage = try #require(run.storage)
        let ledger = try Ledger(store: FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")))
        #expect(await ledger.workingState().benchmarkSession?.aiCreditBudget == 2)
        let charged = try #require(
            records.firstIndex {
                if case .agentCreditsRecorded(_, let credits) = $0.event.kind { return credits == 3.25 }
                return false
            })
        #expect(
            !records.suffix(from: charged + 1).contains {
                if case .runStarted = $0.event.kind { return true }
                return false
            }, "No agent role, including implementation or diagnosis, may start after the budget is spent"
        )
        try Self.expectDrained(records)
        #expect(
            report.entries.first { $0.entryID == "healthy" }?.leaves.contains {
                $0.completedUnattended
            } == true)
        try Self.expectWrittenReports(report, in: fixture.output, containing: ["over-budget", "3.25"])
    }

    @Test func everyStartedRunInEveryRepetitionRecordsTheSelectedVariantAndHarnessBuild() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        let report = try await fixture.replay([fixture.entry("configuration")], runs: 2)
        #expect(report.entries.count == 2)
        for entry in report.entries {
            let records = try await Self.records(entry)
            let starts = records.compactMap { record -> RunID? in
                if case .runStarted(let run, _) = record.event.kind { return run }
                return nil
            }
            try #require(!starts.isEmpty)
            for run in starts {
                let configurations = records.compactMap { record -> RunConfigurationParts? in
                    if case .runConfigurationRecorded(let id, _, let parts) = record.event.kind, id == run {
                        return parts
                    }
                    return nil
                }
                #expect(configurations.count == 1)
                #expect(configurations.first?.pipelineVariant == "relay")
                #expect(configurations.first?.harnessBuild == GH175Fixture.build)
            }
        }
    }

    @Test func fixtureAndFakeAgentsWorkWithTheExistingRepositorySession() async throws {
        let fixture = try await GH175Fixture()
        defer { fixture.cleanUp() }
        try await withHangGuard("GH-175 fixture self-check") {
            let storage = fixture.root.appending(path: "self-check")
            let scanner = ReadinessScanner()
            let scan = await scanner.scan(fixture.source)
            let config = try #require(scan.config)
            let baseline = await BaselineRunner(storage: storage).run(
                config: config, commit: fixture.latest, repo: fixture.source)
            #expect(baseline.passed)
            let failedBaseline = await BaselineRunner(storage: fixture.root.appending(path: "self-check-failure")).run(
                config: config, commit: fixture.failingBaseline, repo: fixture.source)
            #expect(!failedBaseline.passed)
            guard case .repo(let location) = await scanner.locate(fixture.source) else {
                Issue.record("The fixture must be a scannable repository")
                return
            }
            let ready = await scanner.scan(location, baseline: baseline)
            #expect(RepositorySession.blockers(ready.scan).isEmpty)
            let ledger = try Ledger(
                store: FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")))
            try await ledger.record(baseline)
            var settings = HarnessSettings()
            settings.review.level = .none
            let policy = EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main")
            let session = try RepositorySession(
                location: location, storage: storage, ledger: ledger, config: config,
                policy: policy, team: fixture.agents.team, harnessBuild: GH175Fixture.build)
            let ticket = try #require(
                await session.tracker.newTicket(
                    title: "self-check", description: "Prove the fake agents produce a landable change",
                    acceptanceCriteria: ["The value is updated"], blockedBy: [],
                    by: .human(GH175Fixture.login)))
            await session.tracker.addLabel("harness:go", to: ticket.key, by: .human(GH175Fixture.login))
            await session.runUntilFinished()
            let state = await ledger.workingState()
            let node = try #require(state.node(forTicket: ticket.key))
            #expect(node.phase == .proven, "\(node.flags)")
            #expect(await ledger.verifyChain().isIntact)
        }
    }

    private static func isInside(_ child: URL, _ parent: URL) -> Bool {
        child.resolvingSymlinksInPath().path.hasPrefix(parent.resolvingSymlinksInPath().path + "/")
    }

    private static func records(_ run: BenchmarkEntryRunReport) async throws -> [RecordedEvent] {
        let storage = try #require(run.storage)
        let ledger = try Ledger(
            store: FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")))
        #expect(await ledger.verifyChain().isIntact)
        return await ledger.allRecords()
    }

    private static func configurations(_ records: [RecordedEvent]) -> [RunConfigurationParts] {
        records.compactMap {
            if case .runConfigurationRecorded(_, _, let parts) = $0.event.kind { return parts }
            return nil
        }
    }

    private static func expectDrained(_ records: [RecordedEvent]) throws {
        let started = Set(
            records.compactMap { record -> RunID? in
                if case .runStarted(let run, _) = record.event.kind { return run }
                return nil
            })
        let finished = Set(
            records.compactMap { record -> RunID? in
                if case .runFinished(let run, _) = record.event.kind { return run }
                return nil
            })
        #expect(started.isSubset(of: finished))
    }

    private static func expectWrittenReports(
        _ report: BenchmarkReport, in output: URL,
        containing text: [String]
    ) throws {
        let persisted = try JSONDecoder().decode(
            BenchmarkReport.self, from: Data(contentsOf: output.appending(path: "report.json")))
        #expect(persisted.entries.count == report.entries.count)
        for expected in report.entries {
            let actual = try #require(
                persisted.entries.first {
                    $0.entryID == expected.entryID && $0.runIndex == expected.runIndex
                })
            #expect(actual.aiCredits == expected.aiCredits)
            #expect(actual.overBudget == expected.overBudget)
            #expect(
                actual.leaves.map(\.completedUnattended) == expected.leaves.map(\.completedUnattended))
            #expect(actual.leaves.map(\.reason) == expected.leaves.map(\.reason))
        }
        let markdown = try String(contentsOf: output.appending(path: "report.md"), encoding: .utf8)
        for value in text { #expect(markdown.contains(value)) }
    }
}
