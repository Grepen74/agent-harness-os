// Expected API: agentos scan [<repo path>] [--config <file>] uses
// AgentOSAdapters.ScanConfigCommand.run(repository:configFile:readSavedSettings:scan:)
// for trial scans. It takes the saved app settings as encoded data, passes the decoded
// settings or built-in defaults to the readiness scan, and returns the CLI output.
// Diff-only criterion 3: the HarnessApp README and real-repo-mode.md document the
// pre-merge command, its non-zero exit on blockers, and the settings it checks against.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_234Tests {
    @Test func trialScanNamesTheSavedSettingsItCheckedAgainst() async throws {
        let directory = try Self.makeScratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try TrialConfig(in: directory)

        let output = try await fixture.run(readSavedSettings: { fixture.savedSettings })

        try #require(output.contains("Checked against: saved app settings"), "\(output)")
        #expect(!output.contains("Checked against: built-in harness defaults"), "\(output)")
        #expect(output.contains(fixture.savedPolicyBlocker), "\(output)")
        #expect(!output.contains(fixture.defaultPolicyBlocker), "\(output)")
    }

    @Test(arguments: UnavailableSettings.allCases)
    func trialScanNamesTheBuiltInDefaultsWhenSavedSettingsCannotBeRead(_ unavailable: UnavailableSettings) async throws {
        let directory = try Self.makeScratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try TrialConfig(in: directory)

        let output = try await fixture.run(readSavedSettings: { try unavailable.read() })

        try #require(output.contains("Checked against: built-in harness defaults (no saved app settings found)"), "\(output)")
        #expect(!output.contains("Checked against: saved app settings"), "\(output)")
        #expect(output.contains(fixture.defaultPolicyBlocker), "\(output)")
        #expect(!output.contains(fixture.savedPolicyBlocker), "\(output)")
    }

    @Test func usageAdvertisesTheOptionalConfigFileForScan() async throws {
        let products = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [products.appending(path: "agentos"), package.appending(path: ".build/debug/agentos")]
        let executable = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
                                      "Build the package's agentos executable before running CLI acceptance tests.")
        let directory = try Self.makeScratch()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await ProcessRunner.run(executable.path, ["--help"], in: directory,
                                                 timeout: HangGuard.timeout, log: directory.appending(path: "help.log"),
                                                 environmentPolicy: .harness)

        try #require(result.output.contains("usage: agentos"), "\(result.output)")
        let scanUsage = result.output.split(whereSeparator: \.isNewline).first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("agentos scan ")
        }
        #expect(scanUsage?.contains("scan [<repo path>] [--config <file>]") == true, "\(scanUsage ?? "<no scan usage>")")
    }

    enum UnavailableSettings: CaseIterable, Sendable {
        case missing, undecodable, readError

        func read() throws -> Data? {
            switch self {
            case .missing: nil
            case .undecodable: Data("not settings JSON".utf8)
            case .readError: throw CocoaError(.fileReadNoPermission)
            }
        }
    }

    private struct TrialConfig: Sendable {
        let directory: URL
        let file: URL
        let savedSettings: Data
        let savedPolicyBlocker: String
        let defaultPolicyBlocker: String

        init(in directory: URL) throws {
            self.directory = directory
            file = directory.appending(path: "trial config.json")
            var settings = HarnessSettings()
            settings.maxAttempts += 1
            savedSettings = try JSONEncoder().encode(settings)
            let json = """
                {"test": {"command": "swift test"}, "limits": {"maxAttempts": \(settings.maxAttempts + 1)}}
                """
            try Data(json.utf8).write(to: file)
            let usingDefaults = try Self.policyScan(file, settings: HarnessSettings())
            let usingSaved = try Self.policyScan(file, settings: settings)
            defaultPolicyBlocker = try #require(usingDefaults.findings.first { $0.severity == .blocker }?.title)
            savedPolicyBlocker = try #require(usingSaved.findings.first { $0.severity == .blocker }?.title)
            try #require(savedPolicyBlocker != defaultPolicyBlocker, "The fixture must distinguish which settings were used.")
        }

        func run(readSavedSettings: @escaping @Sendable () throws -> Data?) async throws -> String {
            let result = try await withHangGuard("trial config scan") {
                await ScanConfigCommand.run(repository: directory, configFile: file, readSavedSettings: readSavedSettings) {
                    _, configFile, settings in
                    do {
                        return try Self.policyScan(configFile, settings: settings)
                    } catch {
                        Issue.record("Could not scan the trial config at \(configFile.path): \(error)")
                        return ReadinessScan(branch: "main", commit: nil, findings: [])
                    }
                }
            }
            return result.output
        }

        private static func policyScan(_ file: URL, settings: HarnessSettings) throws -> ReadinessScan {
            let config = try RepoConfig.parse(String(contentsOf: file, encoding: .utf8)).config
            let policy = EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main")
            return ReadinessScan(branch: "main", commit: nil, findings: policy.problems)
        }
    }

    private static func makeScratch() throws -> URL {
        let parent = ProcessInfo.processInfo.environment["AGENTOS_GH234_SCRATCH"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        let directory = parent.appending(path: "GH-234-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private final class BundleMarker: NSObject {}
}
