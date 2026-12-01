// API: testsRecorded(files:suite:) and testLayoutChosen(layout:) replay into NodeState.testFiles
// and .leafTestLayout. Workspace.createWorktree(for:keepingTestFiles:updatedTests:) returns
// TestFileRestoration. RepositoryWorkspace.restoreTestFiles compares earlier bytes with
// the fresh checkout, restores only safe paths, and reports taken paths without overwriting them.
// Reconciler passes only safe ownership forward and tells the next test author about collisions.
// Diff review, not tests: 08-leaves-and-parallel-work.md and
// AgentOS/HarnessApp/docs/real-repo-mode.md must describe ticket/feature layouts, the setting/default,
// per-node choice, source markers, ledger ownership, and human-only migration of ticket folders.
import Foundation
import Testing
@testable import AgentOSAdapters
@testable import AgentOSCore

@Suite
struct GH_83Tests {
    @Test(arguments: LandingCopy.allCases)
    func restorationComparesRecordedFilesByBytesWithTheCurrentLandingCopy(copy: LandingCopy) throws {
        let directory = try Self.makeScratchDirectory()
        defer { Self.removeFiles(in: directory) }
        let bytes = Data([0, 255, 13, 10, 128])
        let empty = "Tests/Acceptance/Landing/ArrivalTestsSupport.swift"
        let unrelated = "Tests/Acceptance/Landing/OtherTests.swift"
        var landing = [unrelated: Data("other leaf".utf8)]
        if let content = copy.content(for: bytes) { landing[Self.featureSuite] = content }
        // An existing empty file is the same as an earlier empty file, not a missing file.
        landing[empty] = Data()
        for (path, contents) in landing {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try contents.write(to: file)
        }
        let result = try RepositoryWorkspace.restoreTestFiles(
            recordedFiles: [Self.featureSuite, empty],
            earlierContents: [Self.featureSuite: bytes, empty: Data(), unrelated: Data("not owned".utf8)],
            in: directory
        )

        #expect(FileManager.default.contents(atPath: directory.appending(path: Self.featureSuite).path) ==
                (copy == .different ? copy.content(for: bytes) : bytes))
        #expect(try Data(contentsOf: directory.appending(path: empty)) == Data())
        #expect(try Data(contentsOf: directory.appending(path: unrelated)) == Data("other leaf".utf8))
        #expect(Set(result.restoredFiles) ==
                Set(copy == .different ? [empty] : [Self.featureSuite, empty]))
        #expect(Set(result.takenPaths) == Set(copy == .different ? [Self.featureSuite] : []))
        #expect(!result.restoredFiles.contains(unrelated))
    }

    @Test(arguments: LandingCopy.allCases)
    func aFreshFeatureWorktreeComparesEarlierFilesAgainstTheActualLandingBranch(copy: LandingCopy) async throws {
        let earlier = "this leaf's earlier tests\n"
        let updated = "Tests/Acceptance/Review/ExistingTests.swift"
        var landing = [Self.neighbor: "another leaf's landed tests\n", updated: "original other tests\n"]
        if copy != .absent {
            landing[Self.featureSuite] = copy == .identical ? earlier : "another leaf's taken path\n"
        }
        landing[Self.featureEmpty] = ""
        let fixture = try await Fixture(
            layout: .feature,
            earlier: [
                Self.featureSuite: earlier, Self.featureSupport: "earlier helper\n", Self.featureEmpty: "",
                Self.neighbor: "unowned earlier neighbor\n", updated: "deliberately updated other tests\n",
            ],
            landing: landing, recorded: [Self.featureSuite, Self.featureSupport, Self.featureEmpty],
            updated: [updated]
        )
        defer { fixture.removeFiles() }
        let result = try await fixture.workspace.createWorktree(
            for: Self.spec.id,
            keepingTestFiles: [Self.featureSuite, Self.featureSupport, Self.featureEmpty],
            updatedTests: [updated]
        )
        let directory = fixture.workspace.worktree(for: Self.spec.id)
        let contents = try Self.readFiles(in: directory)

        #expect(try await fixture.workspace.head(of: directory) == fixture.landingCommit,
                "The returned worktree must start at the latest landing commit, not the earlier leaf tip.")
        #expect(contents[Self.featureSuite] == (copy == .different ? landing[Self.featureSuite] : earlier))
        #expect(contents[Self.featureSupport] == "earlier helper\n")
        #expect(contents[Self.featureEmpty] == "")
        #expect(contents[Self.neighbor] == landing[Self.neighbor])
        #expect(contents[updated] == "deliberately updated other tests\n")
        #expect(Set(result.restoredFiles) == Set(
            copy == .different
                ? [Self.featureSupport, Self.featureEmpty]
                : [Self.featureSuite, Self.featureSupport, Self.featureEmpty]
        ))
        #expect(Set(result.takenPaths) == Set(copy == .different ? [Self.featureSuite] : []))
        let snapshot = try #require(try await fixture.workspace.createSnapshot(for: Self.spec.id))
        #expect(try Self.readFiles(in: snapshot) == fixture.landingContents,
                "Restoration must not write back to the landing branch.")
        await fixture.workspace.removeSnapshot(snapshot)
    }

    @Test
    func featureTestsComingBackRestoreAbsentAndIdenticalPathsWithoutRestoringUnrecordedNeighbors() async throws {
        let earlier = [
            Self.featureSuite: Self.suiteSource,
            Self.featureSupport: "private let earlierHelper = 83\n",
            Self.featureEmpty: "",
            Self.neighbor: "earlier branch's unowned file\n",
        ]
        let landing = [
            Self.featureSupport: "private let earlierHelper = 83\n",
            Self.neighbor: "another leaf's landed tests\n",
        ]
        let fixture = try await Fixture(layout: .feature, earlier: earlier, landing: landing,
                                        recorded: [Self.featureSuite, Self.featureSupport, Self.featureEmpty])
        defer { fixture.removeFiles() }
        try await fixture.returnTests()

        let observation = try await fixture.observeAuthor()

        #expect(observation.contents[Self.featureSuite] == Self.suiteSource)
        #expect(observation.contents[Self.featureSupport] == earlier[Self.featureSupport])
        #expect(observation.contents[Self.featureEmpty] == "")
        #expect(observation.contents[Self.neighbor] == landing[Self.neighbor])
        #expect(Set(observation.ownedFiles ?? []) ==
                Set([Self.featureSuite, Self.featureSupport, Self.featureEmpty]))
        #expect(observation.prompt.contains(Self.feedback),
                "The observer must capture the real test-author task and its existing feedback.")
    }

    @Test
    func aTakenFeaturePathPreservesTheLandedFileAndTheAuthorIsToldToChooseAnotherName() async throws {
        let landed = "// Ticket: GH-84\n@Suite struct ArrivalTests {}\n"
        let fixture = try await Fixture(
            layout: .feature,
            earlier: [Self.featureSuite: Self.suiteSource, Self.featureSupport: "private let helper = 83\n"],
            landing: [Self.featureSuite: landed],
            recorded: [Self.featureSuite, Self.featureSupport]
        )
        defer { fixture.removeFiles() }
        try await fixture.returnTests()

        let first = try await fixture.observeAuthor()

        #expect(first.contents[Self.featureSuite] == landed, "Never overwrite the other leaf's landed file.")
        #expect(first.contents[Self.featureSupport] == "private let helper = 83\n")
        #expect(first.ownedFiles?.contains(Self.featureSuite) == false,
                "Relinquish the taken path before giving the author write permission.")
        #expect(first.ownedFiles?.contains(Self.featureSupport) == true)
        #expect(Self.hasTakenPathGuidance(about: Self.featureSuite, in: first.prompt),
                "The sentence naming this path must say it is taken and tell the author to choose another name.")

        // Reopening the ledger must not give the taken file back to this leaf.
        let reloaded = try await fixture.reloadLedger()
        let node = try #require(await reloaded.workingState().nodes[Self.spec.id])
        #expect(node.testFiles?.contains(Self.featureSuite) == false)
        #expect(node.testFiles?.contains(Self.featureSupport) == true)

        let second = try await fixture.observeAuthor(ledger: reloaded)
        #expect(second.contents[Self.featureSuite] == landed)
        #expect(second.ownedFiles?.contains(Self.featureSuite) == false)
    }

    @Test(arguments: [HarnessCommand.retest, .replan])
    func retestAndReplanDropEarlierOwnershipAndDoNotRestoreOldFiles(command: HarnessCommand) async throws {
        let fixture = try await Fixture(
            layout: .feature,
            earlier: [Self.featureSuite: Self.suiteSource, Self.featureSupport: "old helper\n"],
            landing: [Self.neighbor: "landed neighbor\n"],
            recorded: [Self.featureSuite, Self.featureSupport]
        )
        defer { fixture.removeFiles() }
        try await fixture.returnTests()
        try await fixture.append([.flagSet(.needsInput, reason: "A person may start these tests over")])
        await fixture.tracker.send(command)
        var report = RoundReport()
        await fixture.reconciler.intakeSignals(&report, waitingForPreviews: true)
        let history = await fixture.ledger.records(for: Self.spec.id)
        #expect(history.contains {
            if case .signalAccepted(_, let accepted, _) = $0.event.kind { return accepted == command }
            return false
        }, "Exercise the actual human signal rather than clearing the record in the fixture.")
        let resetNode = try #require(await fixture.ledger.workingState().nodes[Self.spec.id])
        #expect(resetNode.testFiles == nil)
        if command == .replan {
            // The new breakdown has reached the leaf check; it has not authored any tests.
            try await fixture.append([.becameLeaf(touches: ["Landing"])])
        }

        let observation = try await fixture.observeAuthor()

        #expect(observation.contents[Self.featureSuite] == nil)
        #expect(observation.contents[Self.featureSupport] == nil)
        #expect(observation.contents[Self.neighbor] == "landed neighbor\n")
        #expect(observation.ownedFiles == nil)
    }

    @Test(arguments: [false, true])
    func ticketTestsComingBackRestoreTheWholeTicketFolderAndUpdatedTests(hasRecord: Bool) async throws {
        let suite = Self.ticketFolder + "/GH_83Tests.swift"
        let helper = Self.ticketFolder + "/GH_83TestsSupport.swift"
        let empty = Self.ticketFolder + "/empty-resource"
        let updated = "Tests/Acceptance/Review/ExistingTests.swift"
        let fixture = try await Fixture(
            layout: AgentOSCore.LeafTestLayout.ticket,
            earlier: [
                suite: "@Suite struct GH_83Tests {}\n", helper: "private let helper = 83\n",
                empty: "", updated: "deliberately updated other tests\n",
                Self.neighbor: "unowned earlier neighbor\n",
            ],
            landing: [
                suite: "landing's copy of the ticket tests\n", updated: "original other tests\n",
                Self.neighbor: "landed neighbor\n",
            ],
            recorded: hasRecord ? [suite] : nil, updated: [updated],
            recordsLayout: hasRecord
        )
        defer { fixture.removeFiles() }
        try await fixture.returnTests()

        let observation = try await fixture.observeAuthor()

        #expect(observation.contents[suite] == "@Suite struct GH_83Tests {}\n")
        #expect(observation.contents[helper] == "private let helper = 83\n",
                "Ticket mode keeps the folder, not merely the recorded main suite file.")
        #expect(observation.contents[empty] == "")
        #expect(observation.contents[updated] == "deliberately updated other tests\n")
        #expect(observation.contents[Self.neighbor] == "landed neighbor\n")
    }

    @Test
    func collisionGuidanceCannotBorrowGenericNamingAdviceFromAnotherSentence() {
        let path = Self.featureSuite
        #expect(Self.hasTakenPathGuidance(
            about: path, in: "\(path) is taken by another leaf; choose another file name."
        ))
        #expect(!Self.hasTakenPathGuidance(
            about: path, in: "Always choose another name if necessary. \(path) is taken by another leaf."
        ))
        #expect(!Self.hasTakenPathGuidance(
            about: path, in: "\(path) is taken by another leaf.\nChoose another name for new helpers."
        ))
        #expect(!Self.hasTakenPathGuidance(
            about: path, in: "\(Self.neighbor) is taken; choose another name. Own file: \(path)"
        ))
    }
}

extension GH_83Tests {
    static let featureSuite = "Tests/Acceptance/Landing/ArrivalTests.swift"
    static let featureSupport = "Tests/Acceptance/Landing/ArrivalTestsSupport.swift"
    static let featureEmpty = "Tests/Acceptance/Landing/ArrivalTests.fixture"
    static let neighbor = "Tests/Acceptance/Landing/NeighborTests.swift"
    static let ticketFolder = "Tests/Acceptance/GH_83Tests"
    static let feedback = "Add a case for an arrival whose departure was cancelled."
    static let suiteSource = "// Ticket: GH-83\n@Suite struct ArrivalTests {}\n"
    static let spec = NodeSpec(
        id: "wn-GH-83", parent: nil, kind: .leaf, title: "Keep acceptance tests on return",
        intent: "Carry forward only this leaf's tests",
        acceptanceCriteria: ["Returned tests preserve landed work"], touches: ["Landing"]
    )

    enum LandingCopy: CaseIterable, Sendable {
        case absent, identical, different

        func content(for earlier: Data) -> Data? {
            switch self {
            case .absent: nil
            case .identical: earlier
            case .different: Data([0, 255, 13, 10, 129])
            }
        }
    }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "(?is)" + pattern, options: .regularExpression) != nil
    }

    static func hasTakenPathGuidance(about path: String, in prompt: String) -> Bool {
        let sentences = prompt.replacingOccurrences(
            of: #"[.!?](?=\s|$)"#, with: "\n", options: .regularExpression
        ).components(separatedBy: .newlines)
        return sentences.contains {
            $0.contains(path)
                && matches($0, #"\b(taken|occupied|collision|conflict|already (exists|landed)|another leaf|not restored)\b"#)
                && matches($0, #"(choose|pick|use).{0,100}(another|different|new).{0,40}(name|path|file)|rename"#)
        }
    }
}
