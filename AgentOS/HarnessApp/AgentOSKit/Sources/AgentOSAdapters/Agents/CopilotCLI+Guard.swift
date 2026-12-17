import AgentOSCore
import Foundation

struct CopilotGuardContext {
    let role: AgentRole
    let task: AgentTask?
    let scope: AgentWriteScope?
    var id: RunID? { task?.run }

    init(role: AgentRole, task: AgentTask? = nil, scope: AgentWriteScope? = nil) {
        self.role = role
        self.task = task
        self.scope = scope
    }
}

extension CopilotCLI {
    func guardUnavailable(version: String?) -> String? {
        guard agentGuard?.mode != .off, agentGuard != nil || preToolUseLaunchArguments != nil,
              let version,
              CopilotRuntimeVersion.lacksPreToolUse(version) else { return nil }
        return "Agent guard is off: Copilot CLI \(version) doesn't support the harness's preToolUse hooks. "
            + "Update Copilot CLI to enable the guard."
    }

    func configureGuard(_ context: CopilotGuardContext, runID: RunID, in directory: URL, log: URL?)
        throws -> CopilotHookAdapter.Launch? {
        guard let configuration = agentGuard, configuration.mode != .off else { return nil }
        guard FileManager.default.isExecutableFile(atPath: configuration.command.path) else {
            let message = "Copilot was not started: the agent guard helper is missing or not executable at "
                + "\(configuration.command.path). Rebuild or reinstall the harness, then retry with harness:retry."
            AgentLog.append(message, to: log)
            throw WorkspaceProblem(message)
        }
        let task = context.task
        let scope = context.scope ?? AgentWriteScope(
            directory: directory, predictedPaths: task.map { task in
                task.spec.predictedPaths.isEmpty ? task.spec.touches : task.spec.predictedPaths
            } ?? [], testArea: task?.testArea ?? "", testFolder: task?.testFolder ?? "",
            recordedTestFiles: task?.recordedTestFiles ?? [], testsLocked: task?.testsLocked ?? false,
            extraReadableDirectories: extraDirectories, protectedPaths: protectedPaths,
            updatableTestAreas: task?.updatableTestAreas)
        return try CopilotHookAdapter().configure(configuration, id: runID, role: context.role, scope: scope, log: log)
    }

    func recordGuardHits(_ launch: CopilotHookAdapter.Launch?) throws {
        guard let launch else { return }
        let hits = try AgentGuardCommand.readHits(at: launch.run.hitRecord)
        AgentRunRecording.current?.record(guardHits: hits)
    }
}

extension CopilotGuardConfiguration {
    /// The CLI calls itself; the app embeds the helper and SwiftPM builds it alongside the test bundle.
    public static func forHarness(mode: AgentGuardMode, storage: URL) -> Self? {
        guard mode != .off else { return nil }
        let bundle = Bundle.main
        let command: URL
        if let executable = bundle.executableURL, executable.lastPathComponent == "agentos" {
            command = executable
        } else if bundle.bundleURL.pathExtension == "app" {
            command = bundle.url(forAuxiliaryExecutable: "agentos")
                ?? bundle.bundleURL.appending(path: "Contents/MacOS/agentos")
        } else {
            // Swift Testing loads the package test bundle into a separate host executable.
            command = Bundle(for: CopilotGuardBundleMarker.self).bundleURL.deletingLastPathComponent()
                .appending(path: "agentos")
        }
        return Self(mode: mode, storage: storage, command: command)
    }
}

private final class CopilotGuardBundleMarker: NSObject {}

extension AgentTeam {
    func withCopilotGuard(_ configuration: CopilotGuardConfiguration) -> Self {
        func configured(_ cli: CopilotCLI) -> CopilotCLI {
            var cli = cli
            if cli.agentGuard == nil { cli.agentGuard = configuration }
            return cli
        }
        let decomposer = (decomposer as? CopilotDecomposer).map { CopilotDecomposer(cli: configured($0.cli)) }
        let testAuthor = (testAuthor as? CopilotTestAuthor).map { CopilotTestAuthor(cli: configured($0.cli)) }
        let implementer = (implementer as? CopilotImplementer).map { CopilotImplementer(cli: configured($0.cli)) }
        var result = Self(name: name, decomposer: decomposer ?? self.decomposer,
                          testAuthor: testAuthor ?? self.testAuthor, implementer: implementer ?? self.implementer)
        result.owner = (owner as? CopilotOwner).map { CopilotOwner(cli: configured($0.cli)) } ?? owner
        result.diagnoser = (diagnoser as? CopilotDiagnoser).map { CopilotDiagnoser(cli: configured($0.cli)) } ?? diagnoser
        result.reviewer = (reviewer as? CopilotReviewer).map { CopilotReviewer(cli: configured($0.cli)) } ?? reviewer
        result.singleOwnerReviewer = (singleOwnerReviewer as? CopilotReviewer)
            .map { CopilotReviewer(cli: configured($0.cli)) } ?? singleOwnerReviewer
        result.runSettings = runSettings
        return result
    }
}
