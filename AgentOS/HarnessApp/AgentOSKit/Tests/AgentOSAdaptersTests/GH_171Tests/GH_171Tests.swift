// The recorded pipeline variant is the effective pipeline: Policy.pipeline for the reconciler, and for a
// RepositorySession the benchmark context's pipelineVariant when one is given (relay otherwise).
// Existing runConfigurationRecorded events and WorkingState.runConfigurations expose the result.
// Reuse scripts/stamp-harness-build.sh <repo> <stamp.json> and
// HarnessBuildStamp.recordedBuild(from: URL?) throws -> HarnessBuild.
// Reviewer-only portions: criterion 2's stamping of EVERY agentos build (build/plugin wiring),
// and criterion 3's command entry point selecting that executable's stamp rather than a runtime
// repository HEAD. Tests exercise stamp contents and real-session recording, not source/build settings.
import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_171Tests {
    /// Run paths that exist in both pipelines: a single-owner leaf has no separate test author or implementer.
    static let sharedPaths: [RunPath] = [.decomposer, .diagnoser, .preview]

    @Test(arguments: sharedPaths)
    func aNamedVariantIsRecordedForEveryReconcilerRunPath(path: RunPath) async throws {
        let fixture = try RunFixture(path: path, variant: "single-owner")
        defer { fixture.files.remove() }
        try await fixture.run()

        let records = await fixture.ledger.allRecords()
        let configuration = try Self.onlyConfiguration(records)
        #expect(configuration.parts.pipelineVariant == "single-owner")
        #expect(configuration.parts.role == path.role)
        #expect(await fixture.agents.calls == 1, "Exercise the agent, not just a synthetic ledger event.")
        try await Self.expectReplay(fixture.ledger, configuration: configuration)
    }

    @Test(arguments: [RunPath.testAuthor, .implementer, .decomposer, .diagnoser, .preview])
    func anOmittedVariantRecordsRelayForEveryReconcilerRunPath(path: RunPath) async throws {
        let fixture = try RunFixture(path: path)
        defer { fixture.files.remove() }
        try await fixture.run()

        let configuration = try Self.onlyConfiguration(await fixture.ledger.allRecords())
        #expect(configuration.parts.pipelineVariant == "relay")
        #expect(configuration.parts.role == path.role)
        #expect(await fixture.agents.calls == 1)
    }

    @Test(arguments: [AgentRole.testAuthor, .implementer, .decomposer, .diagnoser])
    func realRepoRunClaimsUseTheSessionsNamedVariant(role: AgentRole) async throws {
        let files = try Files()
        defer { files.remove() }
        let session = try Self.session(files: files, variant: "single-owner")
        #expect(session.reconciler.policy.pipeline == .singleOwner, "The benchmark variant must decide the pipeline.")
        let configurations = try await Self.recordClaims(session, roles: [role, role])

        #expect(configurations.count == 2)
        for configuration in configurations {
            #expect(configuration.parts.pipelineVariant == "single-owner")
            #expect(configuration.parts.role == role)
            try await Self.expectReplay(session.ledger, configuration: configuration)
        }
    }

    @Test
    func realRepoRunClaimsDefaultToRelayWhenNoVariantIsSupplied() async throws {
        let files = try Files()
        defer { files.remove() }
        let session = try Self.session(files: files)
        let configurations = try await Self.recordClaims(session, roles: Self.nodeRoles)
        #expect(configurations.count == Self.nodeRoles.count)
        #expect(configurations.allSatisfy { $0.parts.pipelineVariant == "relay" })
    }

    @Test(arguments: sharedPaths)
    func changingOnlyTheVariantChangesTheReconcilerRunFingerprint(path: RunPath) async throws {
        let relay = try RunFixture(path: path, variant: "relay")
        defer { relay.files.remove() }
        let alternative = try RunFixture(path: path, variant: "single-owner")
        defer { alternative.files.remove() }
        try await relay.run()
        try await alternative.run()

        let before = try Self.onlyConfiguration(await relay.ledger.allRecords())
        let after = try Self.onlyConfiguration(await alternative.ledger.allRecords())
        try Self.expectOnlyVariantChanged(before, after, pinnedRequirement: path != .preview)
    }

    @Test
    func sessionsDifferingOnlyInVariantHaveDifferentFingerprints() async throws {
        let files = try Files()
        defer { files.remove() }
        let relay = try Self.session(files: files, variant: "relay")
        let alternative = try Self.session(files: files, variant: "single-owner")
        let first = try await Self.recordClaims(relay, roles: Self.nodeRoles)
        let second = try await Self.recordClaims(alternative, roles: Self.nodeRoles)
        for (before, after) in zip(first, second) {
            try Self.expectOnlyVariantChanged(before, after)
        }
        let repeated = try await Self.recordClaims(alternative, roles: Self.nodeRoles)
        for (before, after) in zip(second, repeated) {
            #expect(before.run != after.run)
            #expect(before.parts == after.parts)
            #expect(before.fingerprint == after.fingerprint)
        }
    }

    @Test(arguments: ["", " M tracked.swift\n", "M  staged.swift\n", "?? new.swift\n"])
    func theSharedBuildStampRecordsHEADAndCleanOrModifiedSource(status: String) async throws {
        let files = try Files()
        defer { files.remove() }
        try files.prepareGit(status: status)
        try await files.stamp()

        let build = try HarnessBuildStamp.recordedBuild(from: files.stampFile)
        #expect(build == HarnessBuild(commit: Files.buildCommit, modified: !status.isEmpty))
    }

    @Test
    func aBuildWithoutGitRemovesAnOlderStampAndRecordsUnknown() async throws {
        let files = try Files()
        defer { files.remove() }
        try files.writeStamp(modified: true)
        try files.prepareGit(status: "", hasCommit: false)
        try await files.stamp()

        #expect(!FileManager.default.fileExists(atPath: files.stampFile.path))
        #expect(try HarnessBuildStamp.recordedBuild(from: files.stampFile)
            == HarnessBuild(commit: nil, modified: false))
    }

    @Test(arguments: [false, true])
    func everyRealRepoRunClaimRecordsTheStampedBuildAndModifiedMarker(modified: Bool) async throws {
        let files = try Files()
        defer { files.remove() }
        try files.prepareGit(status: modified ? " M harness.swift\n" : "")
        try await files.stamp()
        let build = try HarnessBuildStamp.recordedBuild(from: files.stampFile)
        let session = try Self.session(files: files, build: build)
        let configurations = try await Self.recordClaims(session, roles: Self.nodeRoles + Self.nodeRoles)

        #expect(configurations.count == Self.nodeRoles.count * 2)
        for configuration in configurations {
            #expect(configuration.parts.harnessBuild == HarnessBuild(commit: Files.buildCommit, modified: modified))
            #expect(configuration.parts.harnessBuild.commit != Files.workedOnCommit)
            try await Self.expectReplay(session.ledger, configuration: configuration)
        }
    }

    @Test
    func anUnstampedCommandSessionRecordsUnknownInsteadOfTheWorkedOnRepositoryCommit() async throws {
        let files = try Files()
        defer { files.remove() }
        let build = try HarnessBuildStamp.recordedBuild(from: nil)
        let session = try Self.session(files: files, build: build)
        let configurations = try await Self.recordClaims(session, roles: Self.nodeRoles)

        #expect(configurations.count == Self.nodeRoles.count)
        #expect(configurations.allSatisfy { $0.parts.harnessBuild == HarnessBuild(commit: nil, modified: false) })
    }

    @Test
    func theReadOnlyGitFixtureAndAllAgentPathsWorkAgainstExistingAPIs() async throws {
        let files = try Files()
        defer { files.remove() }
        try files.prepareGit(status: " M fixture.swift\n")
        let head = try await ProcessRunner.run(
            files.bin.appending(path: "git").path, ["-C", files.repository.path, "rev-parse", "HEAD"],
            in: files.directory, log: files.directory.appending(path: "head.log"), environmentPolicy: .harness)
        #expect(head.status == 0 && head.output == Files.buildCommit + "\n")
        let status = try await ProcessRunner.run(
            files.bin.appending(path: "git").path, ["-C", files.repository.path, "status", "--porcelain"],
            in: files.directory, log: files.directory.appending(path: "status.log"), environmentPolicy: .harness)
        #expect(status.status == 0 && status.output == " M fixture.swift\n")
        for path in [RunPath.testAuthor, .implementer, .decomposer, .diagnoser, .preview] {
            let fixture = try RunFixture(path: path)
            defer { fixture.files.remove() }
            try await fixture.run()
            #expect(await fixture.agents.calls == 1)
            let records = await fixture.ledger.allRecords()
            _ = try Self.onlyConfiguration(records)
            #expect(records.contains {
                if case .runFinished = $0.event.kind { return true }
                if case .previewFinished = $0.event.kind { return true }
                return false
            }, "The fixture must reach durable completion on every existing run path.")
        }
    }

    private static var nodeRoles: [AgentRole] { [.testAuthor, .implementer, .decomposer, .diagnoser] }

    private struct Configuration {
        let run: RunID
        let fingerprint: String
        let parts: RunConfigurationParts
    }

    private static func onlyConfiguration(_ records: [RecordedEvent], run: RunID? = nil) throws -> Configuration {
        let matches = records.compactMap { record -> Configuration? in
            guard case .runConfigurationRecorded(let id, let fingerprint, let parts) = record.event.kind,
                  run == nil || run == id else { return nil }
            return Configuration(run: id, fingerprint: fingerprint, parts: parts)
        }
        try #require(matches.count == 1, "Exactly one configuration must be recorded for the exercised run.")
        return try #require(matches.first)
    }

    private static func expectOnlyVariantChanged(
        _ before: Configuration, _ after: Configuration, pinnedRequirement: Bool = false
    ) throws {
        #expect(before.parts.pipelineVariant == "relay")
        #expect(after.parts.pipelineVariant == "single-owner")
        #expect(before.fingerprint != after.fingerprint)
        var a = try #require(JSONSerialization.jsonObject(with: Hashing.canonicalJSON(before.parts)) as? [String: Any])
        var b = try #require(JSONSerialization.jsonObject(with: Hashing.canonicalJSON(after.parts)) as? [String: Any])
        a.removeValue(forKey: "pipelineVariant")
        b.removeValue(forKey: "pipelineVariant")
        if pinnedRequirement {
            let beforePin = try #require(a.removeValue(forKey: "pinnedWorkflowFingerprint") as? String)
            let afterPin = try #require(b.removeValue(forKey: "pinnedWorkflowFingerprint") as? String)
            #expect(beforePin != afterPin, "The variant changes the pinned workflow fingerprint.")
        }
        #expect(NSDictionary(dictionary: a).isEqual(to: b),
                "Only the variant and its effect on the workflow pin may change the configuration.")
    }

    private static func expectReplay(_ ledger: Ledger, configuration: Configuration) async throws {
        let recorded = try #require(await ledger.workingState().runConfigurations[configuration.run])
        #expect(recorded.parts == configuration.parts)
        #expect(recorded.fingerprint == configuration.fingerprint)
        #expect(configuration.fingerprint == Hashing.sha256(Hashing.canonicalJSON(configuration.parts)))
    }

    private static func recordClaims(_ session: RepositorySession, roles: [AgentRole]) async throws -> [Configuration] {
        var configurations: [Configuration] = []
        for role in roles {
            let run = "run-GH-171-\(UUID().uuidString)"
            let claim = try await session.reconciler.agentRunStarted(run, role)
            #expect(claim.contains {
                if case .runStarted(let id, let recordedRole) = $0 { return id == run && recordedRole == role }
                return false
            })
            try await session.ledger.append(claim.map { LedgerEvent(node: nil, by: .reconciler, kind: $0) })
            configurations.append(try Self.onlyConfiguration(await session.ledger.allRecords(), run: run))
        }
        return configurations
    }

    private static func session(files: Files, variant: String? = nil,
                                build: HarnessBuild = HarnessBuild(commit: nil, modified: false)) throws -> RepositorySession {
        let config = RepoConfig(test: .init(command: "true"),
                                leafTests: .init(target: "FixtureTests", folder: "Tests/FixtureTests"))
        let policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: config, defaultBranch: "main")
        let location = RepositoryLocation(root: files.repository, identity: "GH-171",
                                          branch: "main", commit: Files.workedOnCommit)
        var team = AgentTeam(name: "GH-171", decomposer: UnusedAgents(), testAuthor: UnusedAgents(),
                             implementer: UnusedAgents())
        team.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "high") }
        let storage = files.directory.appending(path: "session-\(UUID().uuidString)")
        let ledger = try Ledger()
        let tracker = LocalTracker(project: "GH-171", store: nil)
        if let variant {
            let benchmark = BenchmarkSessionContext(startedBy: "GH-171", aiCreditBudget: 1_000,
                                                    pipelineVariant: variant, harnessBuild: build)
            return try RepositorySession(location: location, storage: storage, ledger: ledger, config: config,
                                         policy: policy, team: team, tracker: tracker, harnessBuild: build,
                                         benchmark: benchmark)
        }
        return try RepositorySession(location: location, storage: storage, ledger: ledger, config: config,
                                     policy: policy, team: team, tracker: tracker, harnessBuild: build)
    }
}
