// RepositorySession must expose catch-up status, presentation, diff, retry, and terminal-worktree actions.

import AgentOSCore
import Foundation
import Testing
@testable import AgentOSAdapters

@Suite
struct GH_4_3Tests {
    private static let config = RepoConfig(
        test: .init(command: "sh run-tests.sh", only: "{suite}"),
        leafTests: .init(target: "AppTests", folder: "Tests/AppTests/")
    )

    struct Leaf: Decomposer {
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            Breakdown(children: [
                ChildProposal(
                    title: request.spec.title,
                    acceptanceCriteria: request.spec.acceptanceCriteria,
                    touches: ["App"]
                ),
            ])
        }
    }

    struct TestWriter: TestAuthor {
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            let check = task.directory.appending(path: "\(task.testFolder)/check.sh")
            try FileManager.default.createDirectory(at: check.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "true\n".write(to: check, atomically: true, encoding: .utf8)
            return AgentReport()
        }
    }

    struct FileWriter: AgentOSCore.Implementer {
        /// Also writes UI evidence for this ticket; the evidence is removed when it lands.
        var evidenceFor: String?
        func implement(_ task: AgentTask) async throws {
            if task.spec.title == evidenceFor {
                try #"{"snapshotPaths": [], "windowsOpened": true, "windowsClosed": true}"#
                    .write(to: task.directory.appending(path: ".agentos-ui-evidence.json"), atomically: true, encoding: .utf8)
            }
            let path: String
            switch task.spec.title {
            case "A work": path = "Sources/A.swift"
            case "Package work": path = "Package.swift"
            default: path = "safe.txt"
            }
            try "agent \(task.spec.title)\n".write(
                to: task.directory.appending(path: path),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    @Test
    func conflictPreservesLandingBranchAndWorkContinuesOnPreviousBase() async throws {
        let fixture = try await conflictingFixture()
        let tipBeforeCatchUp = fixture.agentosTip

        let reports = await fixture.session.runUntilFinished()

        #expect(try await git(["rev-parse", "agentos/\(fixture.aTicket)"], in: fixture.repo) == tipBeforeCatchUp)
        #expect(reports.allSatisfy { $0.safeStop == nil })
        let conflicts = catchUpConflicts(in: await fixture.session.ledger.allRecords())
        for (ticket, file) in [(fixture.aTicket, "Sources/A.swift"), (fixture.packageTicket, "Package.swift")] {
            let conflict = try #require(conflicts.last { $0.tickets.contains(ticket) })
            #expect(conflict.main == fixture.mainSHA)
            #expect(conflict.files == [file])
            #expect(conflict.tickets == [ticket])
        }

        let laterTicket = await createTicket("Safe work", in: fixture.session)
        await fixture.session.runUntilFinished()
        let laterNode = try #require(await fixture.session.ledger.workingState().node(forTicket: laterTicket))
        #expect(laterNode.phase == .proven)
        #expect(try await git(["merge-base", "--is-ancestor", tipBeforeCatchUp, "agentos/\(fixture.aTicket)"], in: fixture.repo).isEmpty)
    }

    @Test
    func aConflictIsTracedToTheWorkBehindItsLandedEvidenceRemoval() async throws {
        let fixture = try await conflictedFixture(evidenceFor: "A work")

        #expect(try await git(["ls-tree", "--name-only", "agentos/\(fixture.aTicket)", ".agentos-ui-evidence.json"], in: fixture.repo).isEmpty)
        let conflict = try #require(catchUpConflicts(in: await fixture.session.ledger.allRecords()).last {
            $0.tickets.contains(fixture.aTicket)
        })
        #expect(conflict.tickets == [fixture.aTicket])
    }

    @Test
    func bannerAndAttentionNameMainFilesTicketsAndActions() async throws {
        let fixture = try await conflictedFixture()

        let status = await fixture.session.catchUpStatus(for: fixture.aTicket)

        let banner = try #require(status.banner)
        #expect(banner.level == .warning)
        #expect(banner.message.contains("Needs human"))
        #expect(banner.message.contains(fixture.mainSHA))
        #expect(banner.message.contains("Sources/A.swift (\(fixture.aTicket))"))
        #expect(!banner.message.contains("Package.swift"))
        #expect(!banner.message.contains(fixture.packageTicket))
        #expect(banner.message.contains("Agents keep working on the previous main"))

        let item = try #require(status.attentionItems.first)
        #expect(item.scope == .repository)
        #expect(item.title == "Catch-up conflict")
        #expect(item.level == .needsHuman)
        #expect(item.message == banner.message)
        #expect(Set(item.actions) == [.showDiff, .retryCatchUp, .openInTerminal])
    }

    @Test
    func scanReportsBehindConflictAsWarning() async throws {
        let fixture = try await conflictedFixture()

        let finding = try #require(await fixture.session.catchUpStatus(for: fixture.aTicket).scanFinding)

        #expect(finding.severity == .warning)
        #expect(finding.title == "agentos/\(fixture.aTicket) is 1 commit behind main: catch-up conflict in 1 files")
    }

    @Test
    func eachRootTicketGetsOnlyItsOwnConflictAndNeedsHumanBoardStatus() async throws {
        let fixture = try await conflictedFixture()

        let a = try #require(await fixture.session.tracker.ticket(fixture.aTicket))
        let package = try #require(await fixture.session.tracker.ticket(fixture.packageTicket))
        let aComments = a.comments.filter { $0.text.contains("Catch-up conflict") }
        let packageComments = package.comments.filter { $0.text.contains("Catch-up conflict") }

        try #require(aComments.count == 1)
        #expect(aComments[0].text.contains(fixture.mainSHA))
        #expect(aComments[0].text.contains("Sources/A.swift"))
        #expect(!aComments[0].text.contains("Package.swift"))
        try #require(packageComments.count == 1)
        #expect(packageComments[0].text.contains(fixture.mainSHA))
        #expect(packageComments[0].text.contains("Package.swift"))
        #expect(!packageComments[0].text.contains("Sources/A.swift"))
        #expect(a.status == "Needs human")
        #expect(package.status == "Needs human")
        #expect(await fixture.session.tracker.boardColumn(for: fixture.aTicket) == "Needs human")
        #expect(await fixture.session.tracker.boardColumn(for: fixture.packageTicket) == "Needs human")
    }

    @Test
    func diffAndTerminalWorktreeExposeConflictWithoutChangingDeveloperRefsOrCheckout() async throws {
        let fixture = try await conflictedFixture()
        let checkoutBranch = try await git(["branch", "--show-current"], in: fixture.repo)
        let checkoutStatus = try await git(["status", "--porcelain"], in: fixture.repo)
        let mainBefore = try await git(["rev-parse", "main"], in: fixture.repo)
        let landingBefore = try await git(["rev-parse", "agentos/\(fixture.aTicket)"], in: fixture.repo)

        let diff = try await fixture.session.catchUpConflictDiff(for: fixture.aTicket)
        #expect(diff.contains("Sources/A.swift"))
        #expect(diff.contains("agent A work"))
        #expect(diff.contains("developer A"))
        #expect(!diff.contains("agent Package work"))

        let worktree = try await fixture.session.openCatchUpInTerminal(for: fixture.aTicket)
        #expect(try await git(["rev-parse", "MERGE_HEAD"], in: worktree) == fixture.mainSHA)
        #expect(Set(try await git(["diff", "--name-only", "--diff-filter=U"], in: worktree).split(separator: "\n").map(String.init))
                == ["Sources/A.swift"])
        #expect(try await git(["branch", "--show-current"], in: fixture.repo) == checkoutBranch)
        #expect(try await git(["status", "--porcelain"], in: fixture.repo) == checkoutStatus)
        #expect(try await git(["rev-parse", "main"], in: fixture.repo) == mainBefore)
        #expect(try await git(["rev-parse", "agentos/\(fixture.aTicket)"], in: fixture.repo) == landingBefore)
    }

    @Test
    func retryIsExplicitForSameMainAndAutomaticAfterMainMovesAgain() async throws {
        let fixture = try await conflictedFixture()
        let initialConflicts = catchUpConflicts(in: await fixture.session.ledger.allRecords())

        await fixture.session.runUntilFinished()
        #expect(catchUpConflicts(in: await fixture.session.ledger.allRecords()).count == initialConflicts.count)

        await fixture.session.retryCatchUp()
        await fixture.session.runUntilFinished()
        let retriedConflicts = catchUpConflicts(in: await fixture.session.ledger.allRecords())
        for ticket in [fixture.aTicket, fixture.packageTicket] {
            #expect(retriedConflicts.filter { $0.tickets.contains(ticket) }.count
                    == initialConflicts.filter { $0.tickets.contains(ticket) }.count + 1)
        }

        try "another main change\n".write(
            to: fixture.repo.appending(path: "main-only.txt"),
            atomically: true,
            encoding: .utf8
        )
        try await commit("main moves again", in: fixture.repo)
        let laterMain = try await git(["rev-parse", "main"], in: fixture.repo)
        try await fixture.session.ledger.record(Baseline(
            commit: laterMain, passed: true, summary: "Fixture baseline passed", seconds: 0, log: nil))
        await fixture.session.runUntilFinished()
        let conflicts = catchUpConflicts(in: await fixture.session.ledger.allRecords())
        for ticket in [fixture.aTicket, fixture.packageTicket] {
            let own = conflicts.filter { $0.tickets.contains(ticket) }
            #expect(own.count == retriedConflicts.filter { $0.tickets.contains(ticket) }.count + 1)
            #expect(own.last?.main == laterMain)
        }
    }

    @Test
    func manuallyResolvedMergeIsRecognizedAsSuccessfulCatchUp() async throws {
        let fixture = try await conflictedFixture()
        let resolution = FileManager.default.temporaryDirectory.appending(path: "agentos-manual-\(UUID().uuidString)")
        _ = try await git(["worktree", "add", "-q", resolution.path, "agentos/\(fixture.aTicket)"], in: fixture.repo)
        let merge = try await ProcessRunner.run("/usr/bin/env", ["git", "merge", "--no-edit", "main"], in: resolution, environmentPolicy: .harness)
        #expect(merge.status != 0, "A person's merge shows the catch-up conflict: \(merge.output)")
        try "resolved A\n".write(to: resolution.appending(path: "Sources/A.swift"), atomically: true, encoding: .utf8)
        _ = try await git(["add", "Sources/A.swift"], in: resolution)
        _ = try await git(
            ["-c", "user.name=Developer", "-c", "user.email=developer@example.com", "commit", "-q", "--no-edit"],
            in: resolution
        )
        let resolvedTip = try await git(["rev-parse", "HEAD"], in: resolution)
        _ = try await git(["worktree", "remove", resolution.path], in: fixture.repo)

        await fixture.session.runUntilFinished()

        let status = await fixture.session.catchUpStatus(for: fixture.aTicket)
        #expect(status.lastSuccess?.mainSHA == fixture.mainSHA)
        #expect(status.lastSuccess?.newAgentOSMainTip == resolvedTip)
        #expect(status.lastSuccess?.method == .manual)
        #expect(status.conflict == nil)
    }

    private struct Fixture {
        let repo: URL
        let session: RepositorySession
        let aTicket: String
        let packageTicket: String
        let agentosTip: String
        let mainSHA: String
    }

    private func conflictingFixture(evidenceFor: String? = nil) async throws -> Fixture {
        let repo = try await makeRepo()
        let session = try await makeSession(repo, implementer: FileWriter(evidenceFor: evidenceFor))
        let aTicket = await createTicket("A work", in: session)
        await session.runUntilFinished()
        let packageTicket = await createTicket("Package work", in: session)
        await session.runUntilFinished()
        let agentosTip = try await git(["rev-parse", "agentos/\(aTicket)"], in: repo)

        try "developer A\n".write(to: repo.appending(path: "Sources/A.swift"), atomically: true, encoding: .utf8)
        try "developer package\n".write(to: repo.appending(path: "Package.swift"), atomically: true, encoding: .utf8)
        try await commit("developer changes", in: repo)
        let mainSHA = try await git(["rev-parse", "main"], in: repo)
        try await session.ledger.record(Baseline(
            commit: mainSHA, passed: true, summary: "Fixture baseline passed", seconds: 0, log: nil))
        return Fixture(
            repo: repo,
            session: session,
            aTicket: aTicket,
            packageTicket: packageTicket,
            agentosTip: agentosTip,
            mainSHA: mainSHA
        )
    }

    private func conflictedFixture(evidenceFor: String? = nil) async throws -> Fixture {
        let fixture = try await conflictingFixture(evidenceFor: evidenceFor)
        await fixture.session.runUntilFinished()
        return fixture
    }

    private func makeSession(_ repo: URL, implementer: FileWriter = FileWriter()) async throws -> RepositorySession {
        let storage = FileManager.default.temporaryDirectory.appending(path: "agentos-storage-\(UUID().uuidString)")
        let ledger = try Ledger(store: FileLedgerStore(fileURL: storage.appending(path: "ledger.jsonl")))
        let policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: Self.config, defaultBranch: "main")
        let location = RepositoryLocation(
            root: repo,
            identity: "test",
            branch: "main",
            commit: try await git(["rev-parse", "main"], in: repo)
        )
        let team = AgentTeam(name: "Catch-up fixtures", decomposer: Leaf(), testAuthor: TestWriter(), implementer: implementer)
        return try RepositorySession(
            location: location,
            storage: storage,
            ledger: ledger,
            config: Self.config,
            policy: policy,
            team: team
        )
    }

    private func createTicket(_ title: String, in session: RepositorySession) async -> String {
        let ticket = await session.tracker.newTicket(
            title: title,
            description: "Change the file for \(title)",
            acceptanceCriteria: ["The requested file contains the new value"],
            blockedBy: [],
            by: .human("Alice")
        )!
        await session.tracker.addLabel("harness:go", to: ticket.key, by: .human("Alice"))
        return ticket.key
    }

    private func makeRepo() async throws -> URL {
        let repo = FileManager.default.temporaryDirectory.appending(path: "agentos-catch-up-\(UUID().uuidString)")
        let files = [
            "Sources/A.swift": "base A\n",
            "Package.swift": "base package\n",
            "safe.txt": "base safe\n",
            "run-tests.sh": "for f in Tests/AppTests/*/check.sh; do [ -f \"$f\" ] && sh \"$f\" || exit 1; done\n",
            "Tests/AppTests/Existing/check.sh": "true\n",
        ]
        for (path, contents) in files {
            let file = repo.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file, atomically: true, encoding: .utf8)
        }
        _ = try await git(["init", "-q", "-b", "main"], in: repo)
        _ = try await git(["add", "."], in: repo)
        try await commit("initial", in: repo)
        return repo
    }

    private func commit(_ message: String, in directory: URL) async throws {
        _ = try await git(["add", "."], in: directory)
        _ = try await git(
            ["-c", "user.name=Developer", "-c", "user.email=developer@example.com", "commit", "-q", "-m", message],
            in: directory
        )
    }

    private struct RecordedConflict {
        let main: String
        let files: [String]
        let tickets: [String]
    }

    private func catchUpConflicts(in records: [RecordedEvent]) -> [RecordedConflict] {
        records.compactMap { record in
            switch record.event.kind {
            case .catchUpConflicted(let main, let files, let tickets),
                 .requirementCatchUpConflicted(_, let main, let files, let tickets):
                return RecordedConflict(main: main, files: files, tickets: tickets)
            default:
                return nil
            }
        }
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) async throws -> String {
        let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: directory, environmentPolicy: .harness)
        try #require(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
