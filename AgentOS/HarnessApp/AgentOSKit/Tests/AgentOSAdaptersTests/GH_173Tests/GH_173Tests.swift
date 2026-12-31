// Expected API: AgentOSAdapters.BenchmarkCommand.run(arguments:workingDirectory:harnessBuild:start:)
// is the bench command boundary. It returns status/output and calls the injected async runner only
// after checking the entire set and all options. The runner owns cloning, agents and output writes.
// BenchmarkPlan is Codable run metadata containing the decoded BenchmarkSet, outputDirectory,
// variant, runs, harnessBuild and allowModified. Set entries preserve the ticket and optional links.
// Reviewer-only: criterion 6's sample-app.json provenance from simulator demo tickets; its validity
// is tested below. Criteria 1 and 5's CLI wiring is reviewed; usage/status is tested through this
// boundary, without relying on an executable that swift test need not build. No documentation,
// file-layout or build-setup assertions are made.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite
struct GH_173Tests {
    @Test
    func aSetPreservesEveryRequiredFieldAllCategoriesAndOptionalDependencyIDs() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let repositories = [
            fixture.directory.appending(path: "local source").path,
            "https://example.invalid/cross-cutting.git",
            "git@example.invalid:owner/ui.git",
            fixture.directory.appending(path: "harness source").path,
        ]
        let categories = ["small", "cross-cutting", "ui", "harness-core"]
        var entries = categories.enumerated().map { index, category in
            Self.entry(id: "entry-\(index)", repository: repositories[index], category: category)
        }
        entries[0]["blockedBy"] = ["entry-2"]
        entries[3].removeValue(forKey: "id")
        let set = try fixture.writeSet(entries: entries)

        let result = try await fixture.run(set: set)

        try #require(result.status == 0, "\(result.output)")
        let plans = await fixture.probe.plans
        try #require(plans.count == 1, "Only a completely validated set may reach the runner.")
        let plan = try #require(plans.first)
        #expect(plan.set.name == "GH-173 fixture")
        try #require(plan.set.entries.count == entries.count)
        for (index, entry) in plan.set.entries.enumerated() {
            #expect(entry.repository == repositories[index])
            #expect(entry.commit == Self.pinnedCommit)
            #expect(entry.category == categories[index])
            #expect(entry.budget == 4.25)
            #expect(entry.ticket.title == "Weather widget")
            #expect(entry.ticket.description == "Show the forecast on the home screen.")
            #expect(entry.ticket.acceptanceCriteria == ["Shows Celsius", "Shows a weather icon"])
        }
        #expect(plan.set.entries[0].id == "entry-0")
        #expect(plan.set.entries[0].blockedBy == ["entry-2"], "Forward references within the set are valid.")
        #expect(plan.set.entries[3].id == nil)
        #expect(plan.set.entries[3].blockedBy.isEmpty)
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: requiredFields, [false, true])
    func missingRequiredFieldsNameTheEntryAndFieldBeforeAnyEntryStarts(
        field: String, hasID: Bool
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let invalid = Self.removing(field, from: Self.entry(id: hasID ? "invalid-entry" : nil))
        let set = try fixture.writeSet(entries: [Self.entry(id: "valid-first"), invalid])

        let result = try await fixture.run(set: set)

        await fixture.expectRejected(result)
        Self.expectEntryDiagnostic(result.output, hasID: hasID, field: field)
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: requiredFields)
    func nullRequiredFieldsAreNotSilentlyDefaulted(field: String) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        var invalid = Self.entry(id: "invalid-entry")
        if field.hasPrefix("ticket.") {
            var ticket = try #require(invalid["ticket"] as? [String: Any])
            ticket[String(field.dropFirst("ticket.".count))] = NSNull()
            invalid["ticket"] = ticket
        } else {
            invalid[field] = NSNull()
        }
        let set = try fixture.writeSet(entries: [Self.entry(id: "valid-first"), invalid])

        let result = try await fixture.run(set: set)

        await fixture.expectRejected(result)
        Self.expectEntryDiagnostic(result.output, hasID: true, field: field)
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [false, true])
    func anUnknownCategoryStopsTheWholeSetAndNamesTheEntryAndCategory(hasID: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let invalid = Self.entry(id: hasID ? "invalid-entry" : nil, category: "not-a-benchmark-category")
        let set = try fixture.writeSet(entries: [Self.entry(id: "valid-first"), invalid])

        let result = try await fixture.run(set: set)

        await fixture.expectRejected(result)
        Self.expectEntryDiagnostic(result.output, hasID: hasID, field: "category")
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [false, true])
    func anUnknownBlockedByIDStopsTheWholeSetAndNamesTheEntryAndLink(hasID: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        var invalid = Self.entry(id: hasID ? "invalid-entry" : nil)
        invalid["blockedBy"] = ["not-in-this-set"]
        let set = try fixture.writeSet(entries: [Self.entry(id: "valid-first"), invalid])

        let result = try await fixture.run(set: set)

        await fixture.expectRejected(result)
        Self.expectEntryDiagnostic(result.output, hasID: hasID, field: "blockedBy")
        #expect(result.output.contains("not-in-this-set"))
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [false, true])
    func omittedOptionsUseRelayOneRunAndNoModifiedBuildOverride(existingEmptyOutput: Bool) async throws {
        let fixture = try Fixture(existingEmptyOutput: existingEmptyOutput)
        defer { fixture.removeFiles() }
        let result = try await fixture.run(set: fixture.writeSet())

        try #require(result.status == 0, "\(result.output)")
        let plans = await fixture.probe.plans
        try #require(plans.count == 1)
        let plan = try #require(plans.first)
        #expect(plan.variant == "relay")
        #expect(plan.runs == 1)
        #expect(!plan.allowModified)
        #expect(plan.harnessBuild == Self.cleanBuild)
        #expect(plan.outputDirectory.standardizedFileURL == fixture.output.standardizedFileURL)
        try fixture.expectUntouchedOutput()
    }

    @Test
    func anUnknownVariantListsKnownVariantsBeforeAnythingStarts() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let unknown = "nonexistent-gh173-variant"
        let result = try await fixture.run(set: fixture.writeSet(), options: ["--variant", unknown])

        await fixture.expectRejected(result)
        #expect(result.output.contains(unknown))
        #expect(result.output.contains("relay"), "The diagnostic must list known variants.")
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [
        HarnessBuild(commit: nil, modified: false),
        HarnessBuild(commit: pinnedCommit, modified: true),
    ])
    func unknownOrModifiedBuildsNameTheBuildAndExplainTheExplicitOverride(
        build: HarnessBuild
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let result = try await fixture.run(set: fixture.writeSet(), build: build)

        await fixture.expectRejected(result)
        #expect(result.output.contains(build.summary))
        #expect(result.output.contains("--allow-modified"))
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [
        HarnessBuild(commit: nil, modified: false),
        HarnessBuild(commit: pinnedCommit, modified: true),
        cleanBuild,
    ])
    func allowModifiedStartsAndRecordsTheExplicitOverrideInRunMetadata(build: HarnessBuild) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let result = try await fixture.run(
            set: fixture.writeSet(), options: ["--allow-modified"], build: build
        )

        try #require(result.status == 0, "\(result.output)")
        let plans = await fixture.probe.plans
        try #require(plans.count == 1)
        let plan = try #require(plans.first)
        #expect(plan.allowModified)
        #expect(plan.harnessBuild == build)
        let recorded = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any]
        )
        #expect(recorded["allowModified"] as? Bool == true,
                "The override must survive encoding, not just allow validation to proceed.")
        let restored = try JSONDecoder().decode(BenchmarkPlan.self, from: JSONEncoder().encode(plan))
        #expect(restored.allowModified)
        #expect(restored.harnessBuild == build)
        try fixture.expectUntouchedOutput()
    }

    @Test
    func anExplicitRelayVariantAndPositiveRunCountReachTheRunnerUnchanged() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let result = try await fixture.run(
            set: fixture.writeSet(), options: ["--variant", "relay", "--runs", "3"]
        )

        try #require(result.status == 0, "\(result.output)")
        let plans = await fixture.probe.plans
        try #require(plans.count == 1)
        #expect(plans.first?.variant == "relay")
        #expect(plans.first?.runs == 3)
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: ["0", "-1", "1.5", "many", "1e2"])
    func invalidRunCountsExplainThatAPositiveWholeNumberIsRequiredWithoutStarting(value: String) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let result = try await fixture.run(set: fixture.writeSet(), options: ["--runs", value])

        await fixture.expectRejected(result)
        #expect(result.output.contains("--runs"))
        #expect(result.output.localizedCaseInsensitiveContains("positive"))
        #expect(result.output.localizedCaseInsensitiveContains("whole")
                || result.output.localizedCaseInsensitiveContains("integer"))
        try fixture.expectUntouchedOutput()
    }

    @Test(arguments: [false, true])
    func aNonemptyOutputFolderIsRejectedWithAnActionableMessageAndItsContentsIntact(
        nestedOnly: Bool
    ) async throws {
        let fixture = try Fixture(existingEmptyOutput: true)
        defer { fixture.removeFiles() }
        let destination = nestedOnly ? fixture.output.appending(path: "previous run") : fixture.output
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let saved = Data([0, 1, 2, 255])
        try saved.write(to: destination.appending(path: ".existing-result"))
        let before = try Self.snapshot(fixture.output)

        let result = try await fixture.run(set: fixture.writeSet())

        await fixture.expectRejected(result)
        #expect(result.output.contains("--out") || result.output.contains(fixture.output.path))
        #expect(result.output.localizedCaseInsensitiveContains("empty"),
                "Tell the person to choose an empty output folder.")
        #expect(try Self.snapshot(fixture.output) == before)
    }

    @Test(arguments: MissingArgument.allCases)
    func missingSetOrOutputArgumentsPrintBenchUsageAndExitWithStatusTwo(
        missing: MissingArgument
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let arguments = try fixture.arguments(missing: missing)

        let result = try await fixture.invoke(arguments)

        #expect(result.status == 2, "\(result.output)")
        Self.expectUsage(result.output)
        #expect(await fixture.probe.plans.isEmpty)
        try fixture.expectUntouchedOutput()
    }

    @Test
    func aSetFileThatDoesNotExistPrintsUsageAndExitsTwoWithoutCreatingOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let missing = fixture.directory.appending(path: "missing-set.json")
        let result = try await fixture.run(set: missing)

        #expect(result.status == 2, "\(result.output)")
        Self.expectUsage(result.output)
        #expect(await fixture.probe.plans.isEmpty)
        try fixture.expectUntouchedOutput()
    }

    @Test
    func theShippedSampleAppSetPassesTheSameChecksAsAUserSuppliedSet() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let sample = Self.packageDirectory.deletingLastPathComponent()
            .appending(path: "Benchmarks/sample-app.json")
        let result = try await fixture.run(set: sample)

        try #require(result.status == 0, "\(result.output)")
        let plans = await fixture.probe.plans
        try #require(plans.count == 1)
        let plan = try #require(plans.first)
        #expect(!plan.set.name.isEmpty)
        #expect(!plan.set.entries.isEmpty)
        #expect(plan.variant == "relay")
        #expect(plan.runs == 1)
        try fixture.expectUntouchedOutput()
    }

    @Test
    func fixtureJSONOutputSnapshotsAndCommandCaptureWorkWithExistingAPIs() async throws {
        let fixture = try Fixture(existingEmptyOutput: true)
        defer { fixture.removeFiles() }
        let set = try fixture.writeSet()
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: set)) as? [String: Any]
        )
        #expect(object["name"] as? String == "GH-173 fixture")
        let entries = try #require(object["entries"] as? [[String: Any]])
        #expect(entries.first?["budget"] as? Double == 4.25)
        let initial = try Self.snapshot(fixture.output)
        #expect(initial == [:])
        let bytes = Data("saved output".utf8)
        try bytes.write(to: fixture.output.appending(path: "saved.txt"))
        #expect(try Self.snapshot(fixture.output) == ["saved.txt": bytes])
        let stamp = fixture.directory.appending(path: "build.json")
        try JSONEncoder().encode(Self.cleanBuild).write(to: stamp)
        #expect(try HarnessBuildStamp.recordedBuild(from: stamp) == Self.cleanBuild)
        let captured = try await withHangGuard("GH-173 command-capture fixture") {
            try await ProcessRunner.run(
                "/bin/echo", ["GH-173 helper works"], in: fixture.directory,
                log: fixture.directory.appending(path: "echo.log"), environmentPolicy: .harness
            )
        }
        #expect(captured.status == 0)
        #expect(captured.output.trimmingCharacters(in: .whitespacesAndNewlines) == "GH-173 helper works")
    }

    private static let requiredFields = [
        "repository", "commit", "ticket", "ticket.title", "ticket.description",
        "ticket.acceptanceCriteria", "category", "budget",
    ]
    private static let pinnedCommit = "1234567890abcdef1234567890abcdef12345678"
    private static let cleanBuild = HarnessBuild(
        commit: "abcdef0123456789abcdef0123456789abcdef01", modified: false
    )
    private static let packageDirectory = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    enum MissingArgument: CaseIterable, Sendable {
        case both, set, output, outputValue
    }

    private static func entry(
        id: String? = "entry", repository: String = "https://example.invalid/weather.git",
        category: String = "small"
    ) -> [String: Any] {
        var result: [String: Any] = [
            "repository": repository, "commit": pinnedCommit, "category": category, "budget": 4.25,
            "ticket": [
                "title": "Weather widget", "description": "Show the forecast on the home screen.",
                "acceptanceCriteria": ["Shows Celsius", "Shows a weather icon"],
            ],
        ]
        if let id { result["id"] = id }
        return result
    }

    private static func removing(_ field: String, from entry: [String: Any]) -> [String: Any] {
        var result = entry
        if field.hasPrefix("ticket."), var ticket = result["ticket"] as? [String: Any] {
            ticket.removeValue(forKey: String(field.dropFirst("ticket.".count)))
            result["ticket"] = ticket
        } else {
            result.removeValue(forKey: field)
        }
        return result
    }

    private static func expectEntryDiagnostic(_ output: String, hasID: Bool, field: String) {
        if hasID {
            #expect(output.contains("invalid-entry"))
        } else {
            #expect(
                output.range(
                    of: #"(?i)(?:\bentry\s*#?\s*2\b|#\s*2\b)"#, options: .regularExpression
                ) != nil,
                "The diagnostic must explicitly name the second entry, such as 'entry 2' or '#2'."
            )
            if field != "ticket" && field != "ticket.title" {
                #expect(output.contains("Weather widget"))
            }
        }
        #expect(
            output.range(
                of: #"\b"# + NSRegularExpression.escapedPattern(for: field) + #"\b"#,
                options: .regularExpression
            ) != nil,
            "The diagnostic must name the field '\(field)', not just a word in the ticket title."
        )
    }

    private static func expectUsage(_ output: String) {
        #expect(output.localizedCaseInsensitiveContains("usage"))
        #expect(output.contains("agentos bench"))
        #expect(output.contains("--out"))
        #expect(output.contains("--variant"))
        #expect(output.contains("--runs"))
        #expect(output.contains("--allow-modified"))
    }

    private static func snapshot(_ directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for url in try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey]
        ) {
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                result[url.lastPathComponent + "/"] = Data()
                for (path, bytes) in try Self.snapshot(url) {
                    result[url.lastPathComponent + "/" + path] = bytes
                }
            } else {
                result[url.lastPathComponent] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private actor RunnerProbe {
        private(set) var plans: [BenchmarkPlan] = []
        func start(_ plan: BenchmarkPlan) { plans.append(plan) }
    }

    private struct Fixture: Sendable {
        let directory: URL
        let output: URL
        let existingEmptyOutput: Bool
        let probe = RunnerProbe()

        init(existingEmptyOutput: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory
                .appending(path: "GH-173-\(UUID().uuidString)")
            output = directory.appending(path: "benchmark output")
            self.existingEmptyOutput = existingEmptyOutput
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if existingEmptyOutput {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            }
        }

        func writeSet(entries: [[String: Any]] = [GH_173Tests.entry()]) throws -> URL {
            let url = directory.appending(path: "benchmark set.json")
            try JSONSerialization.data(withJSONObject: ["name": "GH-173 fixture", "entries": entries])
                .write(to: url)
            return url
        }

        func arguments(missing: MissingArgument) throws -> [String] {
            switch missing {
            case .both: ["bench"]
            case .set: ["bench", "--out", output.path]
            case .output: ["bench", try writeSet().path]
            case .outputValue: ["bench", try writeSet().path, "--out"]
            }
        }

        func run(
            set: URL, options: [String] = [], build: HarnessBuild = GH_173Tests.cleanBuild
        ) async throws -> BenchmarkCommandResult {
            try await invoke(["bench", set.path, "--out", output.path] + options, build: build)
        }

        func invoke(
            _ arguments: [String], build: HarnessBuild = GH_173Tests.cleanBuild
        ) async throws -> BenchmarkCommandResult {
            try await withHangGuard("GH-173 benchmark preflight") {
                await BenchmarkCommand.run(
                    arguments: arguments, workingDirectory: directory, harnessBuild: build,
                    start: { plan in await probe.start(plan) }
                )
            }
        }

        func expectRejected(_ result: BenchmarkCommandResult) async {
            #expect(result.status != 0, "\(result.output)")
            #expect(await probe.plans.isEmpty, "No entry may start before the whole command is validated.")
        }

        func expectUntouchedOutput() throws {
            #expect(FileManager.default.fileExists(atPath: output.path) == existingEmptyOutput)
            if existingEmptyOutput {
                #expect(try GH_173Tests.snapshot(output).isEmpty)
            }
        }

        func removeFiles() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove GH-173 fixture: \(error)") }
        }
    }
}
