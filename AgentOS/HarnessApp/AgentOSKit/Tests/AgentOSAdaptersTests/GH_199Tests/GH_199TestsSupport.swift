import AgentOSAdapters
@testable import AgentOSCore
import AgentOSSimulation
import Foundation
import Testing

extension GH_199Tests {
    static let runDirectory = URL(filePath: "/guard-fixtures/run", directoryHint: .isDirectory)
    static let extraDirectory = URL(filePath: "/guard-fixtures/reference", directoryHint: .isDirectory)
    static let ticketFolder = "Tests/Acceptance/GH_199_fixtureTests"
    static let unrecordedInTicketFolder = ticketFolder + "/Helper.swift"
    static let otherTest = "Tests/Acceptance/AnotherLeaf/Tests.swift"
    static let approvedOnlyTest = "Tests/Checks/ApprovedOnly.swift"
    static let fingerprintedTest = "Tests/Checks/UpdatedByAuthor.swift"

    enum Layout: String, CaseIterable {
        case legacy, recorded

        var ownFile: String {
            switch self {
            case .legacy: GH_199Tests.ticketFolder + "/GH_199_fixtureTests.swift"
            case .recorded: "Tests/Acceptance/Feature/GuardBehavior.swift"
            }
        }
    }

    static func scope(directory: URL = runDirectory, node: NodeState? = nil) -> GuardWriteScope {
        GuardWriteScope(directory: directory, extraReadableDirectories: [extraDirectory], node: node,
                        testFolder: ticketFolder, updatableTestAreas: ["Tests/Acceptance/", "Tests/Checks/"],
                        protectedPaths: HarnessSettings.protectedPaths)
    }

    static func makeNode(directory: URL, layout: Layout, locked: Bool = true, fingerprinted: Bool = false,
                         predictions: [String] = ["Sources", "Tests/Acceptance", "Tests/ChecksNeighbor"]) async throws
        -> NodeState {
        let ledger = try Ledger()
        let spec = NodeSpec(id: "wn-GH-199-fixture", parent: nil, kind: .leaf, title: "Guard scope",
                            intent: "Protect acceptance tests", acceptanceCriteria: ["Protect tests"],
                            predictedPaths: predictions)
        var events: [EventKind] = [.nodeCreated(spec: spec, ticket: "GH-199-fixture")]
        if layout == .recorded {
            events.append(.testsRecorded(files: [layout.ownFile], suite: spec.testTarget))
        }
        if locked {
            let digest = layout == .recorded
                ? Hashing.digest(ofRecordedFiles: [layout.ownFile], in: directory)
                : Hashing.digest(of: directory.appending(path: ticketFolder))
            events.append(.testsFixed(digest: digest))
        }
        events.append(.testUpdatesApproved(files: [approvedOnlyTest, fingerprintedTest]))
        if fingerprinted {
            let digest = Hashing.digest(ofFiles: [fingerprintedTest], in: directory)
            events.append(.otherTestsUpdated(files: [fingerprintedTest], digest: digest))
        }
        try await ledger.append(events.map { LedgerEvent(node: spec.id, by: .human("Test operator"), kind: $0) })
        return try #require(await ledger.workingState().nodes[spec.id])
    }

    static func withVerificationFixture(layout: Layout,
                                        exercise: (VerificationFixture) async throws -> Void) async throws {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = ProcessInfo.processInfo.environment["GH199_TEST_SCRATCH"].map {
            URL(filePath: $0, directoryHint: .isDirectory)
        } ?? package.appending(path: ".build", directoryHint: .isDirectory)
        let directory = scratch.appending(path: "GH199-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { Self.removeFixturePath(directory) }

        for path in [layout.ownFile, fingerprintedTest] {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("test author's locked contents".utf8).write(to: file)
        }
        let node = try await Self.makeNode(directory: directory, layout: layout, fingerprinted: true)
        let config = RepoConfig(test: .init(command: "true"),
                                leafTests: .init(target: "Acceptance", folder: "Tests/Acceptance",
                                                 updatable: ["Tests/Checks"]))
        let workspace = try RepositoryWorkspace(root: directory, storage: directory, config: config,
                                                landingBranch: "main", defaultBranch: "main")
        let reconciler = Reconciler(ledger: try Ledger(), tracker: LocalTrackerAdapter(tracker: LocalTracker(store: nil)),
                                    external: NoExternalSystem(), workspace: workspace,
                                    artifacts: FileArtifactStore(directory: directory),
                                    checks: CommandCheckRunner(config: config), team: .scripted)
        try await exercise(VerificationFixture(directory: directory, node: node, reconciler: reconciler))
    }

    struct VerificationFixture {
        let directory: URL
        let node: NodeState
        let reconciler: Reconciler

        var scope: GuardWriteScope { GH_199Tests.scope(directory: directory, node: node) }

        func violation(changedFiles: [String]) async throws -> String? {
            try await reconciler.protectedTestsViolation(node, in: directory, changedFiles: changedFiles)
        }

        func violation(afterWriting path: String, alreadyChanged: [String]) async throws -> String? {
            let file = directory.appending(path: path)
            let original = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("implementer's proposed changes".utf8).write(to: file)
            defer {
                if let original {
                    do { try original.write(to: file) }
                    catch { Issue.record("Could not restore the verification fixture: \(error)") }
                } else {
                    GH_199Tests.removeFixturePath(file)
                }
            }
            return try await violation(changedFiles: Array(Set(alreadyChanged + [path])).sorted())
        }
    }

    private static func removeFixturePath(_ path: URL) {
        do { try FileManager.default.removeItem(at: path) }
        catch { Issue.record("Could not clean up the verification fixture: \(error)") }
    }
}
