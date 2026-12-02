import AgentOSCore
import Foundation

struct CopilotGuardContext {
    let role: AgentRole
    let task: AgentTask?
    var id: RunID? { task?.run }

    init(role: AgentRole, task: AgentTask? = nil) {
        self.role = role
        self.task = task
    }
}

extension CopilotCLI {
    func configureGuard(_ context: CopilotGuardContext, runID: RunID, in directory: URL, log: URL?)
        throws -> CopilotHookAdapter.Launch? {
        guard let configuration = agentGuard, configuration.mode != .off else { return nil }
        let task = context.task
        let scope = AgentWriteScope(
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
    /// The CLI calls itself; the app ships a helper that uses the same guard command.
    public static func forHarness(mode: AgentGuardMode, storage: URL) -> Self? {
        guard mode != .off, let executable = Bundle.main.executableURL else { return nil }
        let command = executable.lastPathComponent == "agentos" ? executable
            : Bundle.main.url(forAuxiliaryExecutable: "agentos")
        guard let command, FileManager.default.isExecutableFile(atPath: command.path) else { return nil }
        return Self(mode: mode, storage: storage, command: command)
    }
}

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
