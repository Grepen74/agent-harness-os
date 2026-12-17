import AgentOSCore
import Foundation

struct CopilotGuardContext {
    let role: AgentRole
    let task: AgentTask?
    let scope: AgentWriteScope?
    let id: RunID?

    init(role: AgentRole, task: AgentTask? = nil, scope: AgentWriteScope? = nil, runID: RunID? = nil) {
        self.role = role
        self.task = task
        self.scope = scope
        self.id = runID ?? task?.run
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
        let scope = context.scope ?? AgentWriteScope(directory: directory, task: context.task,
            extraReadableDirectories: extraDirectories, protectedPaths: protectedPaths)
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
        let decomposer = (decomposer as? RuntimeDecomposer)?.withCopilotGuard(configuration)
        let testAuthor = (testAuthor as? RuntimeTestAuthor)?.withCopilotGuard(configuration)
        let implementer = (implementer as? RuntimeImplementer)?.withCopilotGuard(configuration)
        var result = Self(name: name, decomposer: decomposer ?? self.decomposer,
                          testAuthor: testAuthor ?? self.testAuthor, implementer: implementer ?? self.implementer)
        result.owner = (owner as? RuntimeOwner)?.withCopilotGuard(configuration) ?? owner
        result.diagnoser = (diagnoser as? RuntimeDiagnoser)?.withCopilotGuard(configuration) ?? diagnoser
        result.reviewer = (reviewer as? RuntimeReviewer)?.withCopilotGuard(configuration) ?? reviewer
        result.singleOwnerReviewer = (singleOwnerReviewer as? RuntimeReviewer)?.withCopilotGuard(configuration)
            ?? singleOwnerReviewer
        result.runtime = runtime
        result.runSettings = runSettings
        return result
    }
}
