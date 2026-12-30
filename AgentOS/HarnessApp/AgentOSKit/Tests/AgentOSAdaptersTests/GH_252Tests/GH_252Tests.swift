// AgentOSCore.LessonFinder.groups(in:since:known:calendar:) takes typed ledger events and
// returns lesson groups with a stable key, kind, subject, ticket keys, count, examples and confidence.
// Landing diagnoses use EventKind.unreliableTestDiagnosed and legacy classified evidence;
// each batch member counts separately, evidence from the same node and verifier run counts once,
// and diagnoses without suite information use "unknown suite".
@testable import AgentOSCore
import Foundation
import Testing

@Suite struct GH_252Tests {
    @Test func reviewFindingsGroupByStageAndNormalizedFinding() throws {
        let texts = ["  Missing  failure case ", "MISSING FAILURE CASE", "missing\tfailure case"]
        let events = texts.enumerated().flatMap { index, text in
            [
                Self.review(.acceptanceTests, findings: [text, "Issue specific to review \(index)"], on: index + 1),
                Self.review(.change, findings: [], testFindings: [text], on: index + 1),
                Self.review(.change, findings: ["Error has no context"], on: index + 1),
            ]
        }

        let groups = Self.find(events)
        #expect(groups.count == 3)
        #expect(groups.allSatisfy { $0.kind == .reviewFinding && $0.count == 3 })
        #expect(Set(groups.map(\.key)).count == 3)
        for expected in [0, 1, 2] {
            let ids = Set(stride(from: expected, to: events.count, by: 3).map { events[$0].id })
            let group = try #require(groups.first { $0.examples.contains { ids.contains($0.eventID) } })
            #expect(group.examples.allSatisfy { ids.contains($0.eventID) })
        }
    }

    @Test func brokenTestReportsGroupByTestNameDespiteDifferentReasons() throws {
        let reports = [
            Self.broken("SyncTests.resumes", "Fails in a clean workspace", on: 1),
            Self.broken("SyncTests.resumes", "Asserts an obsolete message", on: 2),
            Self.broken("SyncTests.resumes", "Uses the wrong fixture", on: 2),
        ]
        let other = Self.broken("SyncTests.retries", "Uses the wrong fixture", on: 1)

        let groups = Self.find(reports + [other])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .brokenTest)
        #expect(group.count == 3)
        #expect(!group.examples.contains { $0.eventID == other.id })
    }

    @Test func unreliableLandingDiagnosesGroupPerSuiteAndKeepLegacyUnknown() throws {
        let events = [
            Self.landingDiagnosis(["SyncTests", "CacheTests"], on: 1),
            Self.landingDiagnosis(["SyncTests"], batch: true, on: 2),
            Self.landingDiagnosis(["SyncTests"], on: 3),
            Self.landingDiagnosis(["CacheTests"], batch: true, on: 4),
            Self.landingDiagnosis(["CacheTests"], on: 5),
            Self.landingDiagnosis([], on: 6),
            Self.landingDiagnosis([], on: 7),
            Self.landingDiagnosis([], on: 7, attempt: 2),
        ]

        let groups = Self.find(events)
        #expect(groups.count == 3)
        #expect(groups.allSatisfy { $0.kind == .unreliableTest && $0.count == 3 })
        let sync = try #require(groups.first { $0.subject == "SyncTests" })
        let cache = try #require(groups.first { $0.subject == "CacheTests" })
        let unknown = try #require(groups.first { $0.subject == "unknown suite" })
        #expect(Set(sync.tickets) == ["GH-1", "GH-2", "GH-3"])
        #expect(Set(cache.tickets) == ["GH-1", "GH-4", "GH-5"])
        #expect(Set(unknown.tickets) == ["GH-6", "GH-7"])
    }

    @Test func sameSuiteRecurrencesAcrossDifferentLandingsRetainTheirLedgerReferences() throws {
        let suite = "SyncTests"
        let events = [1, 2, 3, 4, 5, 1].enumerated().map { index, ticket in
            Self.landingDiagnosis([suite], batch: index == 1, on: ticket, attempt: index + 1)
        }

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .unreliableTest)
        #expect(group.subject == suite)
        #expect(group.count == 6)
        #expect(Set(group.tickets) == ["GH-1", "GH-2", "GH-3", "GH-4", "GH-5"])
        Self.expectExamples(group, from: events)
    }

    @Test func eachMemberOfOneBatchLandingCountsTowardTheSuiteThreshold() throws {
        let events = (1...3).map {
            Self.landingDiagnosis(["SyncTests"], batch: true, on: $0, landingID: "lb-42")
        }

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .unreliableTest)
        #expect(group.subject == "SyncTests")
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-1", "GH-2", "GH-3"])
    }

    @Test func legacyDiagnosesWithoutSuitesGroupUnderUnknownSuite() throws {
        let legacy = (1...3).map { Self.legacyLandingDiagnosis(on: $0) }

        let groups = Self.find(legacy)
        #expect(groups.count == 1)
        let unknown = try #require(groups.first)
        #expect(unknown.subject == "unknown suite")
        #expect(unknown.kind == .unreliableTest)
        #expect(unknown.count == 3)
        #expect(Set(unknown.tickets) == ["GH-1", "GH-2", "GH-3"])
    }

    @Test func typedLandingDiagnosesReplaceMatchingEvidenceWithoutLosingLegacyOccurrences() throws {
        let suite = "SyncTests"
        let batchID = "lb-42"
        let batchCommit = "282f50a21ccf2d5efd5a2701faa76d895450db26"
        let singleCommits = (1...3).map { "acb432fc946659300c5cf7fd7a10b52ceb99ce0\($0)" }
        let diagnoses = (1...5).map { ticket in
            Self.landingDiagnosis([suite], batch: ticket >= 4, on: ticket,
                                  landingID: ticket >= 4 ? batchID : singleCommits[ticket - 1],
                                  runID: ticket >= 4 ? "verifier-24" : "verifier-\(ticket + 20)")
        }
        let landingEvents: [LedgerEvent] = diagnoses.enumerated().flatMap { index, diagnosis in
            guard case .agent(let run, _) = diagnosis.by else {
                Issue.record("Expected a verifier's typed landing diagnosis")
                return [diagnosis]
            }
            let isBatch = index >= 3
            let evidence = Self.legacyLandingDiagnosis(
                on: index + 1, checkedBy: run,
                check: isBatch ? batchID : "all tests on latest main (landing)",
                commit: isBatch ? batchCommit : singleCommits[index],
                at: isBatch ? diagnosis.at.addingTimeInterval(1) : diagnosis.at)
            return isBatch ? [diagnosis, evidence] : [evidence, diagnosis]
        }
        let earlierRunOnSameCandidate = Self.legacyLandingDiagnosis(
            on: 1, commit: singleCommits[0], at: Self.day.addingTimeInterval(-1))
        let unknownDiagnoses = [
            earlierRunOnSameCandidate, Self.landingDiagnosis([], on: 6), Self.landingDiagnosis([], on: 7),
        ]

        let groups = Self.find(unknownDiagnoses + landingEvents)
        #expect(groups.count == 2)
        let sync = try #require(groups.first { $0.kind == .unreliableTest && $0.subject == suite })
        #expect(sync.count == 5)
        #expect(Set(sync.tickets) == ["GH-1", "GH-2", "GH-3", "GH-4", "GH-5"])
        #expect(sync.confidence == .high)
        Self.expectExamples(sync, from: diagnoses)
        let unknown = try #require(groups.first { $0.kind == .unreliableTest && $0.subject == "unknown suite" })
        #expect(unknown.count == 3)
        #expect(Set(unknown.tickets) == ["GH-1", "GH-6", "GH-7"])
        #expect(unknown.confidence == .medium)
        Self.expectExamples(unknown, from: unknownDiagnoses)
    }

    @Test func escalationsGroupByNormalizedFirstLineOnly() throws {
        let events = [
            Self.event(.flagSet(.escalated, reason: "Missing  approval\nAuth was updated"), on: 1),
            Self.event(.flagSet(.escalated, reason: "MISSING APPROVAL\nCache was updated"), on: 2),
            Self.event(.flagSet(.escalated, reason: "missing approval\nRerun requested"), on: 2),
            Self.event(.flagSet(.escalated, reason: "Runner unavailable\nMissing approval"), on: 3),
            Self.event(.flagSet(.needsInput, reason: "Missing approval"), on: 3),
        ]

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .escalation)
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-1", "GH-2"])
    }

    @Test func matchingEscalationFirstLinesHaveHighConfidenceDespiteDifferentDetails() throws {
        let events = (1...5).map { ticket in
            Self.event(.flagSet(.escalated, reason: "Missing approval.\nDetails for ticket \(ticket)"), on: ticket)
        }

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .escalation)
        #expect(group.confidence == .high)
    }

    @Test func questionsGroupByEachNormalizedQuestionNotByRoleOrSuggestion() throws {
        let events = [
            Self.event(.questionsRaised(role: .testAuthor, questions: [
                "What is the timeout?", AgentQuestion(question: "Use the local cache?", suggestion: "Yes"),
            ]), on: 1),
            Self.event(.questionsRaised(role: .implementer, questions: [
                AgentQuestion(question: "  USE  THE LOCAL CACHE? ", suggestion: "No"),
            ]), on: 2),
            Self.event(.questionsRaised(role: .testAuthor, questions: [
                "Use the\tlocal cache?", "What is the timeout?",
            ]), on: 2),
        ]

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .question)
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-1", "GH-2"])
    }

    @Test func guardHitsGroupByBothRuleAndTarget() throws {
        let target = "Tests/SyncTests.swift"
        let events = [
            Self.guardHit("locked-tests", target, .deny, on: 1),
            Self.guardHit("locked-tests", target, .warn, on: 2),
            Self.guardHit("locked-tests", target, .deny, on: 2),
            Self.guardHit("locked-tests", "Tests/CacheTests.swift", .deny, on: 3),
            Self.guardHit("predicted-paths", target, .warn, on: 3),
        ]

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.kind == .guardHit)
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-1", "GH-2"])
    }

    @Test func bothOccurrenceAndDistinctTicketThresholdsMustBeMet() throws {
        let oneTicket = [1, 1, 1].map { Self.broken("SyncTests.oneTicket", on: $0) }
        let twoHits = [1, 2].map { Self.broken("SyncTests.twoHits", on: $0) }
        let qualifies = [2, 2, 3].map { Self.broken("SyncTests.qualifies", on: $0) }

        let groups = Self.find(oneTicket + twoHits + qualifies)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-2", "GH-3"])
    }

    @Test func groupsProvideDistinctTicketsAndAtMostFiveTraceableExamples() async throws {
        let events = [1, 2, 2, 3, 3, 4, 4].enumerated().map { offset, ticket in
            Self.broken("SyncTests.resumes", on: ticket, at: Self.day.addingTimeInterval(Double(offset)))
        }
        let ledger = try AgentOSCore.Ledger()
        let records = try await ledger.append(Self.history(events))
        let state = await ledger.workingState()
        try #require(state.nodes[Self.node(2)]?.ticket == "GH-2")
        try #require(events.allSatisfy { event in records.contains { $0.event.id == event.id } })

        let groups = LessonFinder.groups(in: records.map(\.event), calendar: Self.calendar)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(!group.key.isEmpty)
        #expect(group.kind == .brokenTest)
        #expect(group.count == 7)
        #expect(group.tickets.count == 4)
        #expect(Set(group.tickets) == ["GH-1", "GH-2", "GH-3", "GH-4"])
        #expect(!group.examples.isEmpty)
        #expect(group.examples.count <= 5)
        #expect(Set(group.examples.map(\.eventID)).count == group.examples.count)
        Self.expectExamples(group, from: events)
    }

    @Test(arguments: [
        ConfidenceCase(tickets: [1, 2, 3, 4, 5, 5], differentLastReason: false, expected: .high),
        ConfidenceCase(tickets: [1, 2, 3, 4, 5, 5], differentLastReason: true, expected: .medium),
        ConfidenceCase(tickets: [1, 2, 3, 4, 4], differentLastReason: false, expected: .medium),
        ConfidenceCase(tickets: [1, 2, 3], differentLastReason: true, expected: .medium),
        ConfidenceCase(tickets: [1, 1, 2], differentLastReason: false, expected: .medium),
        ConfidenceCase(tickets: [1, 1, 2], differentLastReason: true, expected: .low),
    ])
    private func confidenceUsesDistinctTicketsAndEveryNormalizedOccurrenceText(_ scenario: ConfidenceCase) throws {
        let events = scenario.tickets.enumerated().map { index, ticket in
            let reason = if scenario.differentLastReason && index == scenario.tickets.count - 1 {
                "Checks an obsolete value"
            } else {
                index.isMultiple(of: 2) ? "  Fails  on rerun " : "fails\ton rerun"
            }
            return Self.broken("SyncTests.resumes", reason, on: ticket)
        }

        let groups = Self.find(events)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.confidence == scenario.expected)
    }

    @Test func sinceIncludesMidnightAndRechecksThresholdsUsingOnlyThatDayAndLater() throws {
        let before = Self.day.addingTimeInterval(-1)
        let noon = Self.day.addingTimeInterval(12 * 3_600)
        let nextDay = Self.day.addingTimeInterval(24 * 3_600)
        let retained = [
            Self.broken("SyncTests.resumes", on: 1, at: Self.day),
            Self.broken("SyncTests.resumes", on: 1, at: Self.day.addingTimeInterval(1)),
            Self.broken("SyncTests.resumes", on: 2, at: nextDay),
        ]
        let tooOld = [
            Self.broken("SyncTests.resumes", on: 3, at: before),
            Self.broken("SyncTests.retries", on: 2, at: before),
            Self.broken("SyncTests.flushes", on: 2, at: before),
        ]
        let belowThreshold = [
            Self.broken("SyncTests.retries", on: 1, at: Self.day),
            Self.broken("SyncTests.retries", on: 2, at: nextDay),
            Self.broken("SyncTests.flushes", on: 1, at: Self.day),
            Self.broken("SyncTests.flushes", on: 1, at: noon),
            Self.broken("SyncTests.flushes", on: 1, at: nextDay),
        ]

        let groups = Self.find(tooOld + retained + belowThreshold, since: noon)
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.count == 3)
        #expect(Set(group.tickets) == ["GH-1", "GH-2"])
        Self.expectExamples(group, from: retained)
    }

    @Test(arguments: [KnownLesson.Status.promoted, .rejected])
    func knownGroupsNeedAFreshRecurrenceThatMeetsBothThresholds(_ status: KnownLesson.Status) throws {
        let stale = Self.reports("SyncTests.stale", beforeMark: [1, 2, 1], afterMark: [])
        let belowCount = Self.reports("SyncTests.twoNewHits", beforeMark: [1, 2, 1], afterMark: [1, 2])
        let belowTickets = Self.reports("SyncTests.oneNewTicket", beforeMark: [1, 2, 2], afterMark: [1, 1, 1])
        let qualifies = Self.reports("SyncTests.qualifies", beforeMark: [3, 1, 3], afterMark: [1, 2, 2])
        let unmarked = Self.reports("SyncTests.unmarked", beforeMark: [1, 2, 1], afterMark: [])
        let marked = [stale, belowCount, belowTickets, qualifies]
        let marks = try marked.map { events in
            let group = try #require(Self.find(events).first)
            return KnownLesson(key: group.key, status: status, markedAt: Self.day)
        }
        let keptKey = try #require(marks.last?.key)
        let unmarkedKey = try #require(Self.find(unmarked).first?.key)

        let groups = Self.find(marked.flatMap { $0 } + unmarked, known: marks)
        #expect(Set(groups.map(\.key)) == [keptKey, unmarkedKey])
        #expect(groups.count == 2)
        let kept = try #require(groups.first { $0.key == keptKey })
        #expect(kept.count == 3)
        #expect(Set(kept.tickets) == ["GH-1", "GH-2"])
        Self.expectExamples(kept, from: qualifies.filter { $0.at > Self.day })
    }

    private struct ConfidenceCase: Sendable {
        let tickets: [Int]
        let differentLastReason: Bool
        let expected: LessonConfidence
    }

    private static let day = Date(timeIntervalSince1970: 1_735_657_200) // 2025-01-01 midnight, UTC+09.

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3_600)!
        return calendar
    }

    private static func node(_ ticket: Int) -> NodeID { "fixture-node-\(ticket)" }

    private static func history(_ events: [LedgerEvent]) -> [LedgerEvent] {
        let created = (1...8).map { number in
            let spec = NodeSpec(id: Self.node(number), parent: nil, kind: .leaf, title: "Fixture \(number)",
                                intent: "Exercise lesson grouping", acceptanceCriteria: [])
            return Self.event(.nodeCreated(spec: spec, ticket: "GH-\(number)"), on: number,
                              at: Self.day.addingTimeInterval(-86_400))
        }
        return created + events
    }

    private static func find(_ events: [LedgerEvent], since: Date? = nil, known: [KnownLesson] = []) -> [LessonGroup] {
        LessonFinder.groups(in: Self.history(events), since: since, known: known, calendar: Self.calendar)
    }

    private static func event(_ kind: EventKind, on ticket: Int, at: Date = day) -> LedgerEvent {
        LedgerEvent(node: Self.node(ticket), by: .reconciler, kind: kind, at: at)
    }

    private static func review(_ stage: ReviewStage, findings: [String], testFindings: [String]? = nil,
                               on ticket: Int) -> LedgerEvent {
        Self.event(.reviewRecorded(ReviewRecord(stage: stage,
            result: ReviewResult(passed: false, findings: findings, testFindings: testFindings),
            commit: "candidate", uiEvidence: nil)), on: ticket)
    }

    private static func broken(_ name: String, _ reason: String = "Fails on rerun", on ticket: Int,
                               at: Date = day) -> LedgerEvent {
        Self.event(.brokenTestReported(BrokenTestReport(testName: name, reason: reason)), on: ticket, at: at)
    }

    private static func landingDiagnosis(_ suites: [String], batch: Bool = false, on ticket: Int,
                                         attempt: Int = 1, landingID: String? = nil, runID: RunID? = nil) -> LedgerEvent {
        let landing = landingID ?? "\(batch ? "lb" : "candidate")-\(ticket)-\(attempt)"
        return LedgerEvent(node: Self.node(ticket), by: .agent(run: runID ?? "verifier-\(landing)", role: .verifier),
                           kind: .unreliableTestDiagnosed(suites: suites, landing: landing), at: Self.day)
    }

    private static func legacyLandingDiagnosis(on ticket: Int, checkedBy: RunID? = nil,
                                               check: String = "all tests on latest main (landing)",
                                               commit: String? = nil, at: Date = day) -> LedgerEvent {
        let run = checkedBy ?? "legacy-verifier-\(ticket)"
        let evidence = Evidence(check: check, passed: false,
            summary: "Unreliable tests or interference under load", specHash: "fixture",
            builtBy: "builder-\(ticket)", checkedBy: run, artifactPath: "checks.log",
            artifactSHA256: "fixture", commit: commit ?? "legacy-candidate-\(ticket)", failureClassification: .unreliableTests)
        return LedgerEvent(node: Self.node(ticket), by: .agent(run: run, role: .verifier),
                           kind: .evidenceRecorded(evidence), at: at)
    }

    private static func guardHit(_ rule: String, _ target: String, _ decision: GuardHit.Decision,
                                 on ticket: Int) -> LedgerEvent {
        Self.event(.guardHitRecorded(run: UUID().uuidString,
            hit: GuardHit(rule: rule, target: target, decision: decision, reason: "Guard \(decision.rawValue)")),
            on: ticket)
    }

    private static func reports(_ name: String, beforeMark: [Int], afterMark: [Int]) -> [LedgerEvent] {
        beforeMark.enumerated().map { offset, ticket in
            Self.broken(name, on: ticket, at: Self.day.addingTimeInterval(Double(offset - beforeMark.count + 1)))
        } + afterMark.enumerated().map { offset, ticket in
            Self.broken(name, on: ticket, at: Self.day.addingTimeInterval(86_400 + Double(offset)))
        }
    }

    private static func expectExamples(_ group: LessonGroup, from events: [LedgerEvent]) {
        #expect(!group.examples.isEmpty)
        for example in group.examples {
            #expect(events.contains { event in
                guard let node = event.node, let number = (1...8).first(where: { Self.node($0) == node })
                else { return false }
                return event.id == example.eventID && event.at == example.date && example.ticket == "GH-\(number)"
            })
        }
    }
}
