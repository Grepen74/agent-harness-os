// Expected API: LeafTestLayout.ticket/.feature, EventKind.testLayoutChosen(layout:),
// EventKind.testsRecorded(files:suite:), and NodeState.testFiles: [String]? / testSuite: String?.
// The existing Reconciler and CopilotTestAuthor.prompt(for:) expose retention, ledger ownership,
// and the actual instructions delivered to the author. Placement suitability and the generated
// tests' helper visibility/no-shared-hooks rule are review judgments, not mechanical enforcement.
import Foundation
import Testing
import AgentOSAdapters
@testable import AgentOSCore

@Suite(.timeLimit(.minutes(1)))
struct GH_81Tests {
    @Test
    func featureAuthorsAreToldToAddNewFilesAndReuseABehaviourFolder() async throws {
        let fixture = try Fixture(layout: .feature, baseline: Self.existingTests(.trait))
        defer { fixture.removeFiles() }
        try await fixture.start()
        let prompt = try await fixture.authorPrompt()

        Self.expectInstruction(prompt, #"new files"#)
        #expect(prompt.contains(Self.area))
        Self.expectInstruction(prompt, #"reus\w*.{0,120}(existing|fitting|fits)"#)
        Self.expectInstruction(prompt, #"(creat\w*|new folder).{0,160}(only|none|no existing)"#)
        Self.expectInstruction(prompt, #"\b(?:folder|directory) names?\b[^.!?;]{0,80}\bbehavio[u]?r\b"#)
        Self.expectInstruction(prompt, #"\b(?:folder|directory) names?\b[^.!?;]{0,100}\b(?:no|never|without|must not|don't|do not)\b[^.!?;]{0,40}\bticket keys?\b"#)
        Self.expectInstruction(prompt, #"\b(?:folder|directory) names?\b[^.!?;]{0,160}\b(?:don't|do not|must not|never|not)\b[^.!?;]{0,30}\bend\b[^.!?;]{0,30}\bTests\b|\b(?:folder|directory) names?\b[^.!?;]{0,160}\b(?:no|without)\s+(?:a\s+)?Tests\s+suffix\b"#)
        let stillPrescribesTicketSuite = prompt.contains("in a test suite named exactly \(Self.spec.testTarget)")
        #expect(!stillPrescribesTicketSuite, "Feature authors must choose a behaviour name, not the ticket target.")
    }

    @Test(arguments: MarkerStyle.allCases)
    func featureInstructionsDescribeTheSuiteFileHelpersAndTargetsMarkerConvention(style: MarkerStyle) async throws {
        let fixture = try Fixture(layout: .feature, baseline: Self.existingTests(style))
        defer { fixture.removeFiles() }
        try await fixture.start()
        let prompt = try await fixture.authorPrompt()

        Self.expectInstruction(prompt, #"\b(?:one|exactly one|single)\s+(?:test\s+)?suite\b.{0,100}\bbehavio[u]?r\b"#)
        Self.expectInstruction(prompt, #"suite.{0,80}(behavio[u]?r|descriptive)|(behavio[u]?r|descriptive).{0,80}suite"#)
        Self.expectInstruction(prompt, #"\bsuite(?: name)?\b[^.!?;]{0,80}\b(?:ending|ends|must end|should end)\b[^.!?;]{0,30}\bTests\b"#)
        Self.expectInstruction(prompt, #"\bsuite\b.{0,140}\b(?:declared|defined|in)\b.{0,60}(?:<Suite>|SuiteName|[A-Z]\w*Tests)\.swift\b|\bsuite\b.{0,140}\bfile of the same name\b"#)
        Self.expectInstruction(prompt, #"\bhelpers?\b.{0,100}\bonly\b.{0,120}(?:<Suite>|SuiteName|[A-Z]\w*Tests)Support\.swift\b"#)
        Self.expectInstruction(prompt, #"\bhelpers?\b.{0,220}\bprivate\b.{0,60}\bnested\b|\bhelpers?\b.{0,220}\bnested\b.{0,60}\bprivate\b"#)
        Self.expectInstruction(prompt, #"\b(?:no|never|don't|do not|must not)\b.{0,40}\bshared\b.{0,30}\bhooks?\b"#)
        Self.expectInstruction(prompt, #"\b(?:no|never|don't|do not|must not)\b.{0,40}\bshared\b.{0,60}\bextensions?\b"#)
        if style == .comment || style == .xctest {
            let givesCommentMarker = prompt.contains("// Ticket: GH-81")
            #expect(givesCommentMarker, "Use the target's existing Ticket comment marker.")
            Self.expectInstruction(prompt, #"(?:\bmarker\b|// Ticket: GH-81).{0,100}\b(?:directly|immediately)\b.{0,30}\b(?:above|before)\b.{0,40}\b(?:suite(?:'s)? )?declaration\b"#)
        } else {
            let givesTraitMarker = prompt.contains(#"@Suite(.ticket("GH-81"))"#)
            #expect(givesTraitMarker, "Use the ticket trait marker for this Swift Testing target.")
        }
        // Both forms may be explained, but the author must be told how to choose between them.
        Self.expectInstruction(prompt, #"(existing|target).{0,60}tests.{0,120}(form|marker|convention)|same.{0,60}(form|marker|convention)"#)
        if style == .empty {
            Self.expectInstruction(prompt, #"(no tests|no existing tests|none|empty).{0,160}(trait|Swift Testing)"#)
        }
    }

    @Test(arguments: SuiteShape.allCases)
    func featureCommitsKeepEveryNewTestAreaFileAndRecordTheDeclaredSuite(shape: SuiteShape) async throws {
        let files = [
            Self.featureSuite: shape.source,
            Self.featureHelper: "private struct SlotRefillFixture {}\n",
            Self.area + "Landing/Fixtures/SlotRefillTests.json": "{\"slots\":2}\n",
            Self.area + "Scheduling/SlotRefillTestsSchedulingSupport.swift": "private enum SlotRefillSchedule {}\n",
        ]
        let fixture = try Fixture(
            layout: .feature, baseline: Self.existingTests(.trait), edits: files.mapValues { Optional($0) }
        )
        defer { fixture.removeFiles() }
        try await fixture.start()

        let node = try await fixture.node()
        #expect(node.phase == .ready)
        let committed = await fixture.workspace.committedFiles()
        for (file, contents) in files {
            #expect(committed[file] == contents, "New test-area file must survive the author commit: \(file)")
        }
        #expect(Set(node.testFiles ?? []) == Set(files.keys))
        #expect(node.testSuite == Self.behaviourSuite)
        #expect(node.testSuite != Self.spec.testTarget)
        let beforePreflight = try #require(await fixture.preflight.observedNodes.first)
        #expect(Set(beforePreflight.testFiles ?? []) == Set(files.keys))
        #expect(beforePreflight.testSuite == Self.behaviourSuite)

        let replay = try Self.replay(await fixture.ledger.allRecords())
        let restored = try #require(await replay.workingState().nodes[Self.spec.id])
        #expect(Set(restored.testFiles ?? []) == Set(files.keys))
        #expect(restored.testSuite == Self.behaviourSuite)
        #expect(await replay.verifyChain().isIntact)
    }

    @Test
    func featureRerunsCanEditDeleteAndRetainOwnedFilesAndUpdateListedOtherTests() async throws {
        let unchanged = Self.area + "Landing/SlotRefillTestsData.json"
        let removed = Self.area + "Landing/SlotRefillTestsObsolete.swift"
        let added = Self.area + "Landing/SlotRefillTestsMoreSupport.swift"
        let other = Self.area + "Review/ApprovalTests.swift"
        let otherRemoved = Self.area + "Review/ApprovalTestsObsolete.swift"
        let owned = [Self.featureSuite, Self.featureHelper, unchanged, removed]
        let baseline = [
            Self.featureSuite: SuiteShape.attributed.source,
            Self.featureHelper: "private let originalSlotCount = 1\n",
            unchanged: "{\"slots\":1}\n", removed: "private enum ObsoleteSlots {}\n",
            other: "struct ApprovalTests { @Test func approves() {} }\n",
            otherRemoved: "private enum ObsoleteApproval {}\n",
        ]
        let edits: [String: String?] = [
            Self.featureSuite: SuiteShape.attributed.source + "\n// Revised acceptance case\n",
            Self.featureHelper: "private let originalSlotCount = 2\n",
            removed: nil, added: "private enum MoreSlotFixtures {}\n",
            other: "struct ApprovalTests { @Test func approvesRevisedBehaviour() {} }\n",
            otherRemoved: nil,
        ]
        let fixture = try Fixture(
            layout: .feature, baseline: baseline, edits: edits,
            recorded: owned, updatedTests: [other, otherRemoved]
        )
        defer { fixture.removeFiles() }
        try await fixture.start()

        let node = try await fixture.node()
        #expect(node.phase == .ready)
        let committed = await fixture.workspace.committedFiles()
        #expect(committed[Self.featureSuite] == edits[Self.featureSuite]!)
        #expect(committed[Self.featureHelper] == edits[Self.featureHelper]!)
        #expect(committed[unchanged] == baseline[unchanged])
        #expect(committed[removed] == nil)
        #expect(committed[added] != nil)
        #expect(committed[other] == edits[other]!)
        #expect(committed[otherRemoved] == nil)
        #expect(Set(node.testFiles ?? []) == Set([Self.featureSuite, Self.featureHelper, unchanged, added]))
        #expect(node.testSuite == Self.behaviourSuite)
        #expect(Set(node.updatedOtherTests) == Set([other, otherRemoved]))
    }

    @Test
    func featureAuthorsCannotCommitUnlistedChangesToExistingTestsOrProduction() async throws {
        let neighbor = Self.area + "Landing/NeighborTests.swift"
        let deletedNeighbor = Self.area + "Landing/NeighborTestsSupport.swift"
        let ticketNeighbor = Self.area + "\(Self.spec.testTarget)/NotOwned.swift"
        let source = "Sources/Placeholder.swift"
        let deletedSource = "Sources/Removed.swift"
        let outsideAddition = "Sources/NewPlaceholder.swift"
        let lookalikeArea = "Tests/AcceptanceExtra/NotInTheTestArea.swift"
        let baseline = [
            neighbor: "struct NeighborTests {}\n", deletedNeighbor: "private enum NeighborFixture {}\n",
            ticketNeighbor: "private let neighbor = 1\n", source: "let value = 1\n",
            deletedSource: "let remains = true\n",
        ]
        var edits: [String: String?] = [
            neighbor: "struct NeighborTests { let unauthorized = true }\n",
            deletedNeighbor: nil, ticketNeighbor: "private let neighbor = 2\n",
            source: "let value = 2\n", deletedSource: nil,
            outsideAddition: "let placeholder = true\n", lookalikeArea: "struct NotAnAcceptanceTest {}\n",
        ]
        edits[Self.featureSuite] = SuiteShape.attributed.source
        let fixture = try Fixture(layout: .feature, baseline: baseline, edits: edits)
        defer { fixture.removeFiles() }
        try await fixture.start()

        var node = try await fixture.node()
        if node.phase != .ready {
            #expect(node.testsDigest == nil, "A rejected author submission must not fix acceptance tests.")
            let reason = try #require(node.flags[.escalated])
            Self.expectInstruction(reason, #"\b(?:outside|unlisted|unauthori[sz]ed|scope|protected|not allowed)\b"#)
            // Rejection is allowed, but rejecting every submission or discarding all tests is not.
            try await fixture.retry(edits: [Self.featureSuite: SuiteShape.attributed.source])
            node = try await fixture.node()
        }
        #expect(node.phase == .ready, "An authorized submission must be accepted.")
        let accepted = await fixture.workspace.committedFiles()
        #expect(accepted[Self.featureSuite] == SuiteShape.attributed.source)
        #expect(node.testFiles == [Self.featureSuite])
        #expect(node.testSuite == Self.behaviourSuite)
        for (file, contents) in baseline { #expect(accepted[file] == contents) }
        #expect(accepted[outsideAddition] == nil)
        #expect(accepted[lookalikeArea] == nil)
        #expect(Set(node.testFiles ?? []).isDisjoint(with: Set(baseline.keys)))
        #expect(!(node.testFiles ?? []).contains(outsideAddition))
        #expect(!(node.testFiles ?? []).contains(lookalikeArea))
    }

    @Test
    func ticketInstructionsStillNameTheLeafsExactFolderAndSuite() async throws {
        let fixture = try Fixture(layout: LeafTestLayout.ticket)
        defer { fixture.removeFiles() }
        try await fixture.start()
        let prompt = try await fixture.authorPrompt()

        #expect(prompt.contains("\(Self.ticketFolder)/\(Self.spec.testTarget).swift"))
        #expect(prompt.contains("suite named exactly \(Self.spec.testTarget)"))
        Self.expectInstruction(prompt, #"\bsuite named exactly GH_81Tests\b"#)
        #expect(prompt.contains("under \(Self.ticketFolder)/ only"))
        #expect(!prompt.lowercased().contains("feature folder"))
    }

    @Test(arguments: [false, true])
    func ticketCommitsKeepOnlyTheOwnFolderAndListedUpdatesAndRecordTheWholeOwnFolder(explicitLayout: Bool) async throws {
        let ownSuite = Self.ticketFolder + "/\(Self.spec.testTarget).swift"
        let ownHelper = Self.ticketFolder + "/GH_81TestsSupport.swift"
        let unchanged = Self.ticketFolder + "/GH_81TestsData.json"
        let updated = Self.area + "Review/ApprovalTests.swift"
        let neighbor = Self.area + "Landing/NeighborTests.swift"
        let outside = "Sources/Placeholder.swift"
        let baseline = [unchanged: "{}\n", updated: "// old approval\n", neighbor: "// existing neighbor\n"]
        let edits: [String: String?] = [
            ownSuite: "@Suite struct \(Self.spec.testTarget) { @Test func accepts() {} }\n",
            ownHelper: "private enum TicketFixture {}\n",
            updated: "// revised approval\n", neighbor: "// unauthorized edit\n",
            Self.featureSuite: SuiteShape.attributed.source, outside: "let placeholder = true\n",
        ]
        let fixture = try Fixture(
            layout: explicitLayout ? LeafTestLayout.ticket : nil, baseline: baseline, edits: edits, updatedTests: [updated]
        )
        defer { fixture.removeFiles() }
        try await fixture.start()

        let node = try await fixture.node()
        let committed = await fixture.workspace.committedFiles()
        #expect(node.phase == .ready)
        #expect(committed[ownSuite] == edits[ownSuite]!)
        #expect(committed[ownHelper] == edits[ownHelper]!)
        #expect(committed[unchanged] == baseline[unchanged])
        #expect(committed[updated] == edits[updated]!)
        #expect(committed[neighbor] == baseline[neighbor])
        #expect(committed[Self.featureSuite] == nil)
        #expect(committed[outside] == nil)
        #expect(Set(node.testFiles ?? []) == Set([ownSuite, ownHelper, unchanged]))
        #expect(node.testSuite == Self.spec.testTarget)
        #expect(node.updatedOtherTests == [updated])
    }

    @Test
    func ticketAuthorKeepsNewTestsAndRestoresUnlistedEditsAndDeletions() async throws {
        let ownSuite = Self.ticketFolder + "/\(Self.spec.testTarget).swift"
        let source = "Sources/Existing.swift"
        let deletedSource = "Sources/Removed.swift"
        let neighbor = Self.area + "Landing/ExistingTests.swift"
        let deletedNeighbor = Self.area + "Landing/ExistingTestsSupport.swift"
        let outsideAddition = "Sources/New.swift"
        let baseline = [
            source: "let original = true\n", deletedSource: "let retained = true\n",
            neighbor: "struct ExistingTests {}\n", deletedNeighbor: "private enum ExistingFixture {}\n",
        ]
        let suiteContents = "@Suite struct \(Self.spec.testTarget) { @Test func accepts() {} }\n"
        let fixture = try Fixture(layout: .ticket, baseline: baseline, edits: [
            ownSuite: suiteContents, source: "let original = false\n", deletedSource: nil,
            neighbor: "struct UnauthorizedTests {}\n", deletedNeighbor: nil, outsideAddition: "let new = true\n",
        ])
        defer { fixture.removeFiles() }
        try await fixture.start()

        let node = try await fixture.node()
        #expect(node.phase == .ready, "Existing ticket-layout authoring must work with this fixture: \(node.flags)")
        let committed = await fixture.workspace.committedFiles()
        #expect(committed[ownSuite] == suiteContents)
        for (file, contents) in baseline { #expect(committed[file] == contents) }
        #expect(committed[outsideAddition] == nil)
    }
}
