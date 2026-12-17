import AgentOSCore

/// Writes and implements a leaf's acceptance tests in one run, before independent reviews.
public struct RuntimeOwner: Owner, RuntimeRole {
    public let runtime: any AgentRuntime
    let configuration: AgentRuntimeConfiguration

    public init(runtime: any AgentRuntime, configuration: AgentRuntimeConfiguration) {
        self.runtime = runtime
        self.configuration = configuration
    }

    public func build(_ task: AgentTask) async throws -> AgentReport {
        try await writeReport(Self.prompt(for: task), as: .owner, for: task)
    }

    public static func prompt(for task: AgentTask) -> String {
        let locked = task.testsLocked
        let testInstructions = locked ? """
            The acceptance tests are locked. Do not edit any tests, including their helpers or previously approved \
            test updates. If a test itself is broken or contradicts the contract, report a broken acceptance test \
            instead of editing it or working around it. Add "brokenTest": {"testName": "Suite.testName", \
            "reason": "why the test conflicts"} to \(AgentReportFile.name) and stop.
            """ : """
            \(RuntimeTestAuthor.testInstructions(for: task, forOwner: true))
            \(RuntimeTestAuthor.testHelperRules)
            Check that new behaviour tests distinguish the implementation from the old behaviour. Verify any new \
            test helpers against something that already exists before relying on them. Keep and fix your previous \
            tests in place rather than starting over.
            """
        let feedback = task.previousFailure.map {
            "\n\nThe previous attempt had this feedback. Fix each problem with the smallest correct change:\n\($0)"
                + (locked ? "" : RuntimeTestAuthor.earlierBrokenTests(task.earlierBrokenTests)
                    + RuntimeTestAuthor.earlierRounds(task.earlierTestReviews))
        } ?? ""
        let takenPaths = locked ? "" : task.takenTestPaths.map {
            "\n\($0) is taken by landed work; choose another file name and leave the landed file unchanged."
        }.joined()
        let proofInstructions = locked ? "" : "\n" + RuntimeTestAuthor.proofInstructions(for: task)
        let expected = task.expectedAPI.isEmpty ? ""
            : "\nPreviously reported public APIs:\n" + task.expectedAPI.map { "- \($0)" }.joined(separator: "\n")
        let integration = !locked && task.spec.integration ? """

            This is an integration item. Test the combined observations through the siblings' public entry points \
            rather than retesting each child. These tests may already pass; do not invent tests to make them fail.
            """ : ""
        return """
        You are the owner agent in an agent harness. \(task.context)
        The work item is \(task.identity.displayName). Work in this working copy on the leaf's branch.

        \(testInstructions)\(integration)\(takenPaths)

        Implement the change and make the acceptance tests pass. Change only the production code this work item \
        touches (\(task.spec.touches.joined(separator: ", "))) or where a person's answer below allows it. \
        Do not change protected paths or behavior outside the ticket's requested scope. If more scope is needed, \
        don't change those files: add "scopeRequest": {"paths": [repository-relative files], "reason": string} \
        to \(AgentReportFile.name) and stop.
        Build and run the leaf's suite before finishing, as the repo's instructions say. Other work's tests must \
        keep passing. The harness independently reviews the tests and the implementation.
        For experiments, use the writable scratch folder at \(task.scratchDirectory.path) instead of /tmp. \
        \(RolePrompt.unattendedPathRule)
        For UI changes, capture snapshot-test evidence, open and close the affected windows, and capture before \
        and after screenshots. Write .agentos-ui-evidence.json with snapshotPaths, windowsOpened, windowsClosed, \
        beforeScreenshot and afterScreenshot, pointing to real files under .agentos-ui-evidence/. Tests must not \
        write into the repository. Do not claim evidence you did not produce.
        \(RolePrompt.noScreenCaptureRule)\(feedback)\(expected)

        \(RolePrompt.guessingRules(task.guesswork, repositoryConventions: true))
        Report in \(AgentReportFile.name) at the top of your working directory as \
        {"questions": [string or {"question": string, "suggestion": string}], "assumptions": [string], \
        "expectedAPI": [string], "updatedTests": [string]}. List the public production symbols and signatures \
        your tests expect in expectedAPI and the repository-relative paths of other work's test files you updated \
        in updatedTests.\(proofInstructions)
        \(RolePrompt.stopRule(task.guesswork, stop: "write only that report and make no changes",
                              proceed: locked ? "implement the change" : "write the tests and implement the change"))

        \(RolePrompt.dataBlock(task.spec))\(RolePrompt.answersBlock(task.clarifications))
        \(RolePrompt.contextBlock(task.agentContext, includeComments: true))
        """
    }
}
