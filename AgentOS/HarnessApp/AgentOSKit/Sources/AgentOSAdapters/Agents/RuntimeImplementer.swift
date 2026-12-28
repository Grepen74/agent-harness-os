import AgentOSCore
import Foundation

public struct RuntimeImplementer: Implementer, RuntimeRole {
    public let runtime: any AgentRuntime
    let configuration: AgentRuntimeConfiguration

    public init(runtime: any AgentRuntime, configuration: AgentRuntimeConfiguration) {
        self.runtime = runtime
        self.configuration = configuration
    }

    static func prompt(for task: AgentTask) -> String {
        let failure = task.previousFailure.map {
            "\nThe previous attempt failed verification with: \($0)\n" +
            "Fix each problem with the simplest correct change. Don't add caches, extra shared state or " +
            "concurrency unless a problem asks for it: each new mechanism tends to bring new review findings.\n"
        } ?? ""
        let unfinishedFiles = task.unfinishedWork.prefix(40).joined(separator: ", ") + (task.unfinishedWork.count > 40 ? ", …" : "")
        let unfinished = task.unfinishedWork.isEmpty ? "" : """

            An earlier attempt's work wasn't accepted: it failed before submitting (it may have run out of time), or \
            its tests were sent back to be fixed. Its unverified changes are back in your working copy, uncommitted: \(unfinishedFiles). Continue from them instead of \
            starting over: check them, keep what is right, and fix or undo the rest. Reuse before screenshots it \
            already captured in .agentos-ui-evidence/, since the code no longer shows the state before the change.

            """
        let expected = task.expectedAPI.isEmpty
            ? ""
            : "\nThe test author expects these public APIs:\n" + task.expectedAPI.map { "- \($0)" }.joined(separator: "\n") + "\n"
        return """
        You are the implementer agent in an agent harness. \(task.context)
        The work item is \(task.identity.displayName).

        Make the tests in \(task.testFolder)/ pass by changing the code this work item touches: \
        \(task.spec.touches.joined(separator: ", ")), and other code where a person's answer below allows it. \
        If the tests can only pass by changing other code that no answer allows, don't change it and don't report \
        a broken test (the test author can't widen what you may change): write \(AgentReportFile.name) as \
        {"scopeRequest": {"paths": [repository-relative files], "reason": string}} saying why, and finish. A person \
        decides, and your changes so far are kept. The tests are READ-ONLY: changing any test makes your work \
        fail verification, and so does changing the agents' instruction files. Other work items' tests must keep \
        passing too. Run the tests before finishing. You only submit; an independent verifier decides if it's done.
        Do not change behavior outside the ticket's requested scope. For experiments, use the writable scratch folder \
        at \(task.scratchDirectory.path) instead of /tmp. You may write experiments there without approval; its \
        contents are excluded from the submitted implementation. \(RolePrompt.unattendedPathRule)
        For UI changes, capture snapshot-test evidence and actually open and close the affected windows. \
        Capture before and after screenshots. Write .agentos-ui-evidence.json at the worktree root as \
        {"snapshotPaths": [string], "windowsOpened": Bool, "windowsClosed": Bool, \
        "beforeScreenshot": string, "afterScreenshot": string}, with paths to real evidence files in \
        .agentos-ui-evidence/ in this worktree. They are committed with your work for the review and removed \
        before it lands. Tests must not write into the repository. Do not claim evidence you did not produce. \
        \(RolePrompt.noScreenCaptureRule)
        \(failure)\(unfinished)\(expected)
        If an acceptance test itself is impossible or contradicts the available public contract, report a broken \
        acceptance test instead of changing it or working around it. Write \(AgentReportFile.name) as \
        {"questions": [], "assumptions": [], "brokenTest": \
        {"testName": string, "reason": string}}. Name the test as Suite.testName (for example FlowTests.someTest), \
        so the harness can tell this item's tests from other work's. Report another work item's test the same \
        way when it expects behaviour this item's criteria deliberately change: the test author may update it. \
        Each report sends the tests back for a round, so before reporting, run the whole test suite once and \
        report every such test together: name one in testName and list each other one in reason, as \
        Suite.testName with why it conflicts. If one of them lives outside the folders where tests may be \
        updated, name that one in testName. A test that fails only sometimes (it passes when run again, on its \
        own or in the whole suite, with nothing changed) is flaky, not broken: don't report it, and don't let it \
        stop you submitting; the harness's checks deal with flaky tests. A test that fails every time in the \
        whole suite but not on its own is not flaky: if your change causes that, fix your change; otherwise \
        it's a conflict to report. Your changes so far are kept for your next attempt. Only if the code already meets every \
        acceptance criterion without any change (for example because other work delivered it), change nothing \
        and write {"alreadySatisfied": true}; the verifier then checks the branch as it is. Passing tests are \
        not enough: a refactor's tests pass before the work too, and criteria such as file layout or size \
        still need the change. If the previous failure is a review finding about the \
        acceptance tests, report the broken test instead: you cannot fix it, and changing nothing stops the item \
        until a person looks. Otherwise the report may be omitted.

        \(RolePrompt.dataBlock(task.spec))\(RolePrompt.answersBlock(task.clarifications))
        \(RolePrompt.contextBlock(task.agentContext, includeComments: false))
        """
    }

    public func implement(_ task: AgentTask) async throws -> AgentReport {
        try await writeReport(Self.prompt(for: task), as: .implementer, for: task, includeComments: false)
    }
}
