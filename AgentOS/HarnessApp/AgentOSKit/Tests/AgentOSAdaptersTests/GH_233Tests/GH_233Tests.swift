// Expected API: agentos scan <repo> [--config <file>] delegates to AgentOSAdapters.ScanCommand.run,
// which takes argv after "scan", the directory for relative paths, the harness repo-storage root,
// and a reader for the app's saved harnessSettings data. It returns CLI output and exit status.
import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite struct GH_233Tests {
    @Test(arguments: [
        "{",
        Fixture.config(extra: #""tracker": {"type": "committed-tracker"}, "committedTypo": true"#),
    ])
    func trialReportsTheSameFindingsAsTheConfigOnMain(_ committedConfig: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitRepo(config: committedConfig)
        let requestedLimit = HarnessSettings().maxAttempts + 1
        let trial = """
            {
                "build": {"prepare": "xcodegen generate --spec App/project.yml"},
                "test": {"command": "swift test", "only": "--filter {suite}"},
                "limits": {"maxAttempts": \(requestedLimit)},
                "tracker": {"type": "trial-tracker"},
                "trialTypo": true
            }
            """
        try fixture.writeTrial(trial, named: "trial config.json")
        let referenceRepo = try await fixture.commitRepo(config: trial, named: "committed-reference")
        let reference = await ReadinessScanner().scan(referenceRepo).scan.findings
        let output = try await fixture.scan(trial: "trial config.json")

        for check in ["config", "config.leafTests", "config.policy", "xcode.hotspot", "tracker"] {
            let expected = reference.filter { $0.check == check && (check != "config" || $0.severity == .warning) }
            try #require(!expected.isEmpty, "The committed fixture must exercise \(check)")
            for finding in expected {
                #expect(output.hasFinding(finding.title, severity: finding.severity), "\(output.text)")
            }
        }
        let hotspot = try #require(reference.first { $0.check == "xcode.hotspot" && $0.severity == .info })
        #expect(!output.hasFinding(hotspot.title, severity: .warning), "\(output.text)")
        #expect(!output.hasFinding(".agentos/config.json can't be read", severity: .blocker), "\(output.text)")
        #expect(!output.hasFinding(#"Unknown tracker "committed-tracker""#, severity: .blocker), "\(output.text)")
        #expect(!output.hasFinding("Unknown keys in .agentos/config.json: committedTypo", severity: .warning), "\(output.text)")
        #expect(output.status == 1, "\(output.text)")
    }

    enum SavedSettings: CaseIterable { case readable, missing, corrupt }

    @Test(arguments: SavedSettings.allCases)
    func policyUsesSavedSettingsOrFallsBackToDefaults(_ settings: SavedSettings) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitRepo()
        let defaults = HarnessSettings()
        let savedLimit = defaults.maxAttempts + 1
        switch settings {
        case .readable:
            var saved = defaults
            saved.maxAttempts = savedLimit
            try fixture.saveSettings(JSONEncoder().encode(saved))
        case .corrupt:
            try fixture.saveSettings(Data("not a settings object".utf8))
        case .missing: break
        }
        let requestedLimit = savedLimit + 1
        try fixture.writeTrial(Fixture.config(extra: #""limits": {"maxAttempts": \#(requestedLimit)}"#))

        let output = try await fixture.scan(trial: Fixture.trialName)
        let appliedLimit = settings == .readable ? savedLimit : defaults.maxAttempts
        #expect(output.hasFinding(
            "Repo config raises max attempts per leaf from \(appliedLimit) to \(requestedLimit)", severity: .blocker
        ), "\(output.text)")
        #expect(output.status == 1, "\(output.text)")
    }

    enum BaselineState: CaseIterable { case missing, failed, passed, stale }

    @Test(arguments: BaselineState.allCases)
    func trialBaselineIsAlwaysAnInfoFinding(_ baselineState: BaselineState) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitRepo()
        if baselineState != .missing {
            try await fixture.recordBaseline(passed: baselineState != .failed, stale: baselineState == .stale)
        }
        try fixture.writeTrial(Fixture.config(extra: #""trialTypo": true"#))

        let output = try await fixture.scan(trial: Fixture.trialName)
        let baseline = output.findings.filter { $0.title.hasPrefix("Baseline") }
        let info = try #require(baseline.first, "\(output.text)")
        #expect(baseline.count == 1, "\(output.text)")
        #expect(info.severity == .info, "\(output.text)")
        #expect(info.title == "Baseline not checked for a trial config", "\(output.text)")
        #expect(info.lines.contains { line in
            guard let command = line.range(of: "agentos baseline "),
                  let option = line.range(of: " --config ", range: command.upperBound..<line.endIndex) else {
                return false
            }
            return line[command.upperBound..<option.lowerBound].contains(Fixture.repoName)
                && line[option.upperBound...].contains(Fixture.trialName)
        }, "\(output.text)")
        #expect(output.hasFinding("Unknown keys in .agentos/config.json: trialTypo", severity: .warning), "\(output.text)")
        #expect(!output.findings.contains { $0.severity == .blocker }, "\(output.text)")
        #expect(output.status == 0, "\(output.text)")
    }

    @Test(arguments: [nil, "{", #"{"test": "swift test"}"#] as [String?])
    func missingOrInvalidTrialFileIsNamedInABlocker(_ contents: String?) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitRepo()
        try await fixture.recordBaseline(passed: true)
        let name = "bad trial.json"
        if let contents {
            try fixture.writeTrial(contents, named: name)
        }

        let output = try await fixture.scan(trial: name)
        #expect(output.findings.contains { finding in
            finding.severity == .blocker && finding.lines.contains { $0.contains(name) }
        }, "\(output.text)")
        #expect(output.status == 1, "\(output.text)")
    }

    @Test(arguments: [false, true])
    func trialLeavesCheckoutIndexRefsAndHarnessDataUntouched(_ hasExistingStorage: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.commitRepo()
        // Scan must neither refresh an index with unstaged edits nor run a configured command.
        try fixture.write("unstaged", to: fixture.repo.appending(path: "README.md"))
        try fixture.write("untracked", to: fixture.repo.appending(path: "untracked.txt"))
        let relativeTrial = "\(Fixture.repoName)/\(Fixture.trialName)"
        try fixture.writeTrial(
            Fixture.config(command: "touch must-not-run", extra: #""trialTypo": true"#),
            named: relativeTrial
        )
        if hasExistingStorage {
            try await fixture.recordBaseline(passed: false)
            try fixture.saveSettings(JSONEncoder().encode(HarnessSettings()))
        }
        let repoBefore = try Fixture.tree(at: fixture.repo)
        let harnessBefore = try Fixture.tree(at: fixture.harness)

        let output = try await fixture.scan(trial: relativeTrial)
        #expect(output.hasFinding("Unknown keys in .agentos/config.json: trialTypo", severity: .warning), "\(output.text)")
        #expect(output.status == 0, "\(output.text)")
        #expect(try Fixture.tree(at: fixture.repo) == repoBefore)
        #expect(try Fixture.tree(at: fixture.harness) == harnessBefore)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: "must-not-run").path))
    }

    @Test(arguments: [false, true])
    func ordinaryScanUsesMainConfigNotTheUncommittedEdit(_ mainHasBlocker: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let blocked = Fixture.config(extra: #""tracker": {"type": "invalid-tracker"}"#)
        let ready = Fixture.config()
        try await fixture.commitRepo(config: mainHasBlocker ? blocked : ready)
        try await fixture.recordBaseline(passed: true)
        let checkout = Fixture.config(extra: #""tracker": {"type": "checkout-tracker"}"#)
        try await fixture.checkoutBranch(config: checkout)

        let before = try await fixture.scan()
        try fixture.write(mainHasBlocker ? ready : blocked, to: fixture.repo.appending(path: RepoConfig.path))
        let after = try await fixture.scan()

        for output in [before, after] {
            #expect(output.hasFinding(#"Unknown tracker "invalid-tracker""#, severity: .blocker) == mainHasBlocker,
                    "\(output.text)")
            #expect(!output.hasFinding(#"Unknown tracker "checkout-tracker""#, severity: .blocker), "\(output.text)")
            #expect(output.hasFinding("Baseline passes on main", severity: .info), "\(output.text)")
            #expect(output.status == (mainHasBlocker ? 1 : 0), "\(output.text)")
        }
    }

    private struct Output {
        struct Diagnostic {
            let severity: Finding.Severity
            let title: String
            var lines: [String]
        }

        let text: String
        let status: Int32

        var findings: [Diagnostic] {
            let markers: [(String, Finding.Severity)] = [("⛔️ ", .blocker), ("⚠️ ", .warning), ("ℹ️ ", .info)]
            var diagnostics: [Diagnostic] = []
            for line in text.components(separatedBy: .newlines) {
                if let (marker, severity) = markers.first(where: { line.hasPrefix($0.0) }) {
                    let title = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
                    diagnostics.append(Diagnostic(severity: severity, title: title, lines: [title]))
                } else if line.hasPrefix(" "), let index = diagnostics.indices.last {
                    diagnostics[index].lines.append(line)
                }
            }
            return diagnostics
        }

        func hasFinding(_ title: String, severity: Finding.Severity) -> Bool {
            findings.contains { $0.title == title && $0.severity == severity }
        }
    }

    private struct Fixture {
        static let repoName = "readiness-fixture"
        static let trialName = "trial.json"

        let directory: URL
        var repo: URL { directory.appending(path: Self.repoName) }
        var harness: URL { directory.appending(path: "harness") }
        var storage: URL { harness.appending(path: "repos") }
        var settings: URL { harness.appending(path: "settings.json") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "gh-233-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }

        static func config(command: String = "swift test", extra: String? = nil) -> String {
            """
            {
                "test": {"command": "\(command)", "only": "--filter {suiteRegex}"},
                "leafTests": {"target": "AppTests", "folder": "Tests/AppTests"}\(extra.map { ",\n    " + $0 } ?? "")
            }
            """
        }

        @discardableResult
        func commitRepo(config: String = Self.config(), named name: String = Self.repoName) async throws -> URL {
            let root = directory.appending(path: name)
            for (file, contents) in [
                RepoConfig.path: config,
                "README.md": "# Fixture",
                "AGENTS.md": "Build with swift build and test with swift test.",
                "CONTRIBUTING.md": "## Definition of Done\nTests pass.",
                "Package.swift": #"targets: [.testTarget(name: "AppTests")]"#,
                "Tests/AppTests/ExampleTests.swift": "import Testing",
                "App/project.yml": "targets: {AppTests: {type: bundle.unit-test}}",
                "App/App.xcodeproj/project.pbxproj": "PBXGroup",
            ] {
                try write(contents, to: root.appending(path: file))
            }
            try await git(["init", "-q", "-b", "main", "--template="], in: root)
            try await commitFiles(in: root)
            return root
        }

        func checkoutBranch(config: String) async throws {
            try await git(["switch", "-q", "-c", "other-branch"], in: repo)
            try write(config, to: repo.appending(path: RepoConfig.path))
            try await commitFiles(in: repo)
        }

        private func commitFiles(in root: URL) async throws {
            try await git(["add", "--force", "."], in: root)
            try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                           "-c", "commit.gpgsign=false", "commit", "-qm", "Fixture"], in: root)
        }

        private func git(_ arguments: [String], in root: URL) async throws {
            let result = try await ProcessRunner.run("/usr/bin/git", arguments, in: root, timeout: .seconds(60),
                                                     environmentPolicy: .harness,
                                                     environment: ["GIT_CONFIG_NOSYSTEM": "1",
                                                                   "GIT_CONFIG_GLOBAL": "/dev/null"])
            try #require(result.status == 0, "\(arguments): \(result.output)")
        }

        func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func writeTrial(_ text: String, named name: String = Self.trialName) throws {
            try write(text, to: directory.appending(path: name))
        }

        func saveSettings(_ data: Data) throws {
            try FileManager.default.createDirectory(at: harness, withIntermediateDirectories: true)
            try data.write(to: settings)
        }

        func recordBaseline(passed: Bool, stale: Bool = false) async throws {
            let located = await ReadinessScanner().locate(repo)
            guard case .repo(let location) = located else {
                try #require(Bool(false), "The fixture must have a default branch")
                return
            }
            let ledger = try Ledger(store: RepositoryStorage.ledgerStore(for: location.identity, in: storage))
            let commit = stale ? String(repeating: "0", count: location.commit.count) : location.commit
            try await ledger.record(Baseline(commit: commit, passed: passed, summary: "Fixture checks",
                                             seconds: 0, log: nil))
        }

        func scan(trial: String? = nil) async throws -> Output {
            let settingsFile = settings
            let result = try await ScanCommand.run(
                arguments: [Self.repoName] + (trial.map { ["--config", $0] } ?? []),
                workingDirectory: directory, storageRoot: storage,
                readSavedSettings: { try? Data(contentsOf: settingsFile) })
            return Output(text: result.output, status: result.status)
        }

        // Compare only a disposable fixture, including hidden files such as its index and refs.
        static func tree(at root: URL) throws -> [URL: Data] {
            guard FileManager.default.fileExists(atPath: root.path) else { return [:] }
            var result: [URL: Data] = [root: Data()]
            for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
                if try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    result.merge(try tree(at: file), uniquingKeysWith: { first, _ in first })
                } else {
                    result[file] = try Data(contentsOf: file)
                }
            }
            return result
        }
    }
}
