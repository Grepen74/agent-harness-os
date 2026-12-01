// API: Reconciler.runRound(waitForAgents:) checks a leaf whose ledger records
// EventKind.leafTestLayoutChosen(layout:) and testsRecorded(files:suite:).
// Outcomes are observable in WorkingState, tracker comments, and Reviewer calls.
// All GH-82 criteria are behavioral; none require a documentation/source-only check.
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_82Tests {
    @Test(arguments: StructuralMistake.allCases)
    func invalidFeatureStructureReturnsToTheAuthorBeforeReview(mistake: StructuralMistake) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .feature, submission: mistake.submission)

        let before = try await fixture.node()
        let after = try await fixture.runAuthor()

        await fixture.expectReturned(before: before, after: after)
        let comments = await fixture.tracker.comments
        #expect(comments.contains { comment in
            let text = comment.lowercased()
            switch mistake {
            case .noSuite:
                return text.contains("suite")
                    && ["exactly one", "no suite", "0 suites", "found 0"].contains(where: text.contains)
            case .twoExplicit, .twoImplicit, .twoXCTest, .twoInOneFile:
                return text.contains("suite")
                    && ["exactly one", "more than one", "multiple suites", "2 suites", "found 2"]
                        .contains(where: text.contains)
            case .explicitWithoutSuffix, .implicitWithoutSuffix, .xctestWithoutSuffix:
                return comment.contains("SlotRefill") && comment.contains("Tests")
                    && ["suffix", "end in", "ends in", "end with", "ends with"].contains(where: text.contains)
            case .explicitInWrongFile, .implicitInWrongFile, .xctestInWrongFile:
                return comment.contains("SlotRefillTests.swift")
            }
        }, "The return comment must identify the specific structural failure")
    }

    @Test(arguments: MarkerMistake.allCases)
    func featureSuitesRequireExactlyOneMarkerForThisExactTicket(mistake: MarkerMistake) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .feature, submission: mistake.submission)

        let before = try await fixture.node()
        let after = try await fixture.runAuthor()

        await fixture.expectReturned(before: before, after: after)
        let comments = await fixture.tracker.comments
        #expect(comments.contains {
            let text = $0.lowercased()
            return text.contains("marker") || $0.contains("GH-53")
        })
    }

    @Test(arguments: SuiteForm.allCases, [
        "Tests/OtherTarget/Deep/Existing.swift",
        "Tests/Acceptance/Behavior/Unrecorded.swift",
    ])
    func anUnrecordedSuiteAnywhereUnderTheTestAreaBlocksTheSameName(
        form: SuiteForm, otherPath: String
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let submission = Submission(
            own: [Self.suitePath: Self.validSuite],
            other: [otherPath: form.source(name: "SlotRefillTests", marker: false)]
        )
        try await fixture.seed(layout: .feature, submission: submission)

        let before = try await fixture.node()
        let after = try await fixture.runAuthor()

        await fixture.expectReturned(before: before, after: after)
        #expect(await fixture.tracker.comments.contains {
            let text = $0.lowercased()
            return text.contains("slotrefilltests")
                && ["duplicate", "unique", "another", "already"].contains(where: text.contains)
        })
    }

    @Test(arguments: SuiteForm.allCases)
    func oneCorrectlyNamedAndMarkedFeatureSuiteProceedsToPreflightAndReview(form: SuiteForm) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        // Declarations in comments and strings are not additional suites or markers.
        let support = #"""
        private struct SlotRefillTestsHelper {
            let sample = """
            @Suite(.ticket("GH-5"))
            struct SlotRefillTests {}
            """
        }
        // @Suite struct AnotherTests {}
        /* final class OldTests: XCTestCase {} */
        """#
        let submission = Submission(
            own: [
                Self.suitePath: form.source(name: "SlotRefillTests", marker: true),
                Self.folder + "/SlotRefillTestsSupport.swift": support,
            ],
            other: [
                "Tests/OtherTarget/UnrelatedTests.swift": "@Suite struct UnrelatedTests {}",
                "Sources/Examples/Example.swift": "@Suite struct SlotRefillTests {}",
            ]
        )
        try await fixture.seed(layout: .feature, submission: submission)

        let after = try await fixture.runAuthor()

        await fixture.expectReviewed(after)
    }

    @Test func testsFixedInPlaceExcludeAllTheirEarlierRecordedFilesFromUniqueness() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let helper = Self.folder + "/SlotRefillTestsSupport.swift"
        let submission = Submission(
            own: [Self.suitePath: Self.validSuite, helper: "private struct SlotRefillTestsHelper {}"],
            changed: [helper]
        )
        try await fixture.seed(layout: .feature, submission: submission, earlierReview: true)

        let before = try await fixture.node()
        let after = try await fixture.runAuthor()

        #expect(before.reviews.count == 1)
        await fixture.expectReviewed(after)
        #expect(after.reviews.count == before.reviews.count + 1)
        #expect(await fixture.calls.reviewRounds == [2])
    }

    @Test func aReturnedSuiteCanBeCorrectedAtTheSamePathAndReviewedOnTheNextAuthorRun() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(
            layout: .feature,
            submission: Submission(own: [Self.suitePath: "@Suite struct SlotRefillTests {}"])
        )
        let before = try await fixture.node()
        let returned = try await fixture.runAuthor()
        await fixture.expectReturned(before: before, after: returned)

        await fixture.workspace.replace(Submission(own: [Self.suitePath: Self.validSuite]))
        let corrected = try await fixture.runAuthor()

        #expect(corrected.phase == .ready)
        #expect(corrected.testsDigest != nil)
        #expect(corrected.flags[.escalated] == nil)
        #expect(await fixture.calls.reviewRounds == [1])
        #expect(await fixture.calls.authorFeedback.last?.isEmpty == false)
    }

    @Test func theReturnCommentNamesEveryFailedCheckAndPreservesEarlierReviewRounds() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let submission = Submission(
            own: [Self.folder + "/Misnamed.swift": #"@Suite(.ticket("GH-5")) struct Refill {}"#],
            other: ["Tests/OtherTarget/Existing.swift": "@Suite struct Refill {}"]
        )
        try await fixture.seed(layout: .feature, submission: submission, earlierReview: true)
        let before = try await fixture.node()

        let after = try await fixture.runAuthor()

        await fixture.expectReturned(before: before, after: after)
        #expect(before.reviews.count == 1)
        let comments = await fixture.tracker.comments
        #expect(comments.contains { comment in
            let text = comment.lowercased()
            let suffix = comment.contains("Refill") && comment.contains("Tests")
                && ["suffix", "end in", "ends in", "end with", "ends with"].contains(where: text.contains)
            let filename = comment.contains("Refill.swift")
            let marker = text.contains("marker") || comment.contains("GH-53")
            let duplicate = comment.contains("Tests/OtherTarget/Existing.swift")
            return suffix && filename && marker && duplicate
        }, "One return comment must identify the suite suffix, filename, ticket marker, and uniqueness failures")
    }

    @Test(arguments: StructuralMistake.allCases)
    func ticketLayoutDoesNotApplyFeatureStructureChecks(mistake: StructuralMistake) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .ticket, submission: mistake.submission)

        await fixture.expectReviewed(try await fixture.runAuthor())
    }

    @Test(arguments: MarkerMistake.allCases)
    func ticketLayoutDoesNotRequireFeatureTicketMarkers(mistake: MarkerMistake) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .ticket, submission: mistake.submission)

        await fixture.expectReviewed(try await fixture.runAuthor())
    }

    @Test func ticketLayoutAllowsDuplicateSuiteNamesToReachPreflightAndReview() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .ticket, submission: Submission(
            own: [Self.suitePath: Self.validSuite],
            other: ["Tests/OtherTarget/Existing.swift": "@Suite struct SlotRefillTests {}"]
        ))

        await fixture.expectReviewed(try await fixture.runAuthor())
    }

    @Test func theFixtureExercisesTheExistingCompilerReturnPathWithoutAReview() async throws {
        let fixture = try Fixture(compilerMistake: true)
        defer { fixture.removeFiles() }
        try await fixture.seed(layout: .ticket, submission: Submission(own: [Self.suitePath: Self.validSuite]))
        let before = try await fixture.node()

        let after = try await fixture.runAuthor()

        await fixture.expectReturned(before: before, after: after)
        #expect(await fixture.calls.events == ["author", "preflight"])
        #expect(await fixture.tracker.comments.contains { $0.contains("fixture compiler diagnostic") })
    }
}

extension GH_82Tests {
    private static let folder = "Tests/Acceptance/Behavior"
    private static let suitePath = folder + "/SlotRefillTests.swift"
    private static let validSuite = SuiteForm.explicit.source(name: "SlotRefillTests", marker: true)

    enum SuiteForm: CaseIterable, Sendable {
        case explicit, implicit, xctest

        func source(name: String, marker: Bool) -> String {
            switch self {
            case .explicit:
                let attribute = marker ? #"@Suite(.ticket("GH-53"))"# : "@Suite"
                return """
                import Testing
                \(attribute)
                struct \(name) {
                    @Test func refillsTheAvailableSlot() {}
                }
                """
            case .implicit:
                return """
                import Testing
                \(marker ? "// Ticket: GH-53\n" : "")struct \(name) {
                    @Test func refillsTheAvailableSlot() {}
                }
                """
            case .xctest:
                return """
                import XCTest
                \(marker ? "// Ticket: GH-53\n" : "")final class \(name): XCTestCase {
                    func testRefillsTheAvailableSlot() {}
                }
                """
            }
        }
    }

    enum StructuralMistake: CaseIterable, Sendable {
        case noSuite, twoExplicit, twoImplicit, twoXCTest, twoInOneFile
        case explicitWithoutSuffix, implicitWithoutSuffix, xctestWithoutSuffix
        case explicitInWrongFile, implicitInWrongFile, xctestInWrongFile

        var submission: Submission {
            switch self {
            case .noSuite:
                return Submission(own: [GH_82Tests.suitePath: "private struct SlotRefillTestsHelper {}"])
            case .twoExplicit, .twoImplicit, .twoXCTest:
                let form: SuiteForm = self == .twoExplicit ? .explicit : self == .twoImplicit ? .implicit : .xctest
                return Submission(own: [
                    GH_82Tests.suitePath: form.source(name: "SlotRefillTests", marker: true),
                    GH_82Tests.folder + "/OtherTests.swift": form.source(name: "OtherTests", marker: false),
                ])
            case .twoInOneFile:
                return Submission(own: [
                    GH_82Tests.suitePath: GH_82Tests.validSuite + "\n@Suite struct OtherTests {}",
                ])
            case .explicitWithoutSuffix, .implicitWithoutSuffix, .xctestWithoutSuffix:
                let form: SuiteForm = self == .explicitWithoutSuffix ? .explicit
                    : self == .implicitWithoutSuffix ? .implicit : .xctest
                return Submission(own: [
                    GH_82Tests.folder + "/SlotRefill.swift": form.source(name: "SlotRefill", marker: true),
                ])
            case .explicitInWrongFile, .implicitInWrongFile, .xctestInWrongFile:
                let form: SuiteForm = self == .explicitInWrongFile ? .explicit
                    : self == .implicitInWrongFile ? .implicit : .xctest
                return Submission(own: [
                    GH_82Tests.folder + "/Misnamed.swift": form.source(name: "SlotRefillTests", marker: true),
                ])
            }
        }
    }

    enum MarkerMistake: CaseIterable, Sendable {
        case missing, duplicateTraits, bothForms, shorterKey, longerKey, wrongCase
        case markerOnHelper, markerOnlyInStringsAndComments, markerSeparatedFromDeclaration
        case xctestMissing, xctestWrongKey

        var submission: Submission {
            let source: String
            switch self {
            case .missing:
                source = "@Suite struct SlotRefillTests {}"
            case .duplicateTraits:
                source = #"@Suite(.ticket("GH-53"), .ticket("GH-53")) struct SlotRefillTests {}"#
            case .bothForms:
                source = """
                @Suite(.ticket("GH-53"))
                // Ticket: GH-53
                struct SlotRefillTests {}
                """
            case .shorterKey:
                source = #"@Suite(.ticket("GH-5")) struct SlotRefillTests {}"#
            case .longerKey:
                source = #"@Suite(.ticket("GH-530")) struct SlotRefillTests {}"#
            case .wrongCase:
                source = #"@Suite(.ticket("gh-53")) struct SlotRefillTests {}"#
            case .markerOnHelper:
                source = """
                // Ticket: GH-53
                private struct SlotRefillTestsHelper {}
                @Suite struct SlotRefillTests {}
                """
            case .markerOnlyInStringsAndComments:
                source = #"""
                // Example: @Suite(.ticket("GH-53"))
                private let ticketExample = ".ticket(\"GH-53\")"
                @Suite struct SlotRefillTests {}
                """#
            case .markerSeparatedFromDeclaration:
                source = """
                // Ticket: GH-53
                private let unrelated = 0
                struct SlotRefillTests { @Test func refills() {} }
                """
            case .xctestMissing:
                source = SuiteForm.xctest.source(name: "SlotRefillTests", marker: false)
            case .xctestWrongKey:
                source = """
                // Ticket: GH-5
                final class SlotRefillTests: XCTestCase { func testRefills() {} }
                """
            }
            return Submission(own: [GH_82Tests.suitePath: source])
        }
    }

    struct Submission: Sendable {
        let own: [String: String]
        var other: [String: String] = [:]
        var changed: [String]?
        var changedFiles: [String] { changed ?? own.keys.sorted() }
    }
}
