import AgentOSCore
import Foundation

public struct RuntimeTestAuthor: TestAuthor, RuntimeRole {
    public let runtime: any AgentRuntime
    let configuration: AgentRuntimeConfiguration

    public init(runtime: any AgentRuntime, configuration: AgentRuntimeConfiguration) {
        self.runtime = runtime
        self.configuration = configuration
    }

    public func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
        try await writeReport(Self.prompt(for: task), as: .testAuthor, for: task)
    }

    /// "One test per criterion" and "never the source text" can't both hold for a criterion about a document; the
    /// reviewer checks those against the diff at the change stage.
    static let sourceOnlyCriteriaRule = "A criterion that only source text, documents or build setup can show " +
        "(what documentation describes, file layout, code moved unchanged, access levels, build settings) gets no " +
        "test: the reviewer checks it against the diff once the work is built. Name such criteria in the comment " +
        "at the top of the file instead of testing them."

    /// The rules for tests it writes (no fixed sleeps, say) once had it "fixing" other work's tests it only had to
    /// point at a new branch, and restoring them from memory, round after round of review.
    static let otherTestsRule = "In another work item's test, change only the lines this ticket's behaviour requires and " +
        "leave everything else exactly as it is, even code that breaks the rules here for tests you write (a fixed " +
        "sleep, say): those rules are for your own tests. To restore something there, copy it from git history " +
        "(git log and git show on that file), never from memory, and check with git diff on that file that only the " +
        "lines this ticket's behaviour requires differ."

    static func approvedTests(_ files: [String], forOwner: Bool = false) -> String {
        guard !files.isEmpty else { return "" }
        return """

        A person approved these tests for this node's test author:
        \(files.map { "- \($0)" }.joined(separator: "\n"))
        You may update approved tests where this ticket's change requires it, even when no criterion names them.
        Tests not approved still require a ticket criterion deliberately changing what they check.
        Approval never overrides the updatable test areas or protected paths. List every updated file in updatedTests.
        \(forOwner ? "" : "The implementer still may not change these tests.")

        """
    }

    /// The implementer's earlier broken-test reports. A round for review findings once undid a fixture fix one of
    /// them needed, because neither the reviewer nor the author saw why it was there.
    static func earlierBrokenTests(_ reports: [String]) -> String {
        guard !reports.isEmpty else { return "" }
        return "\n\nBefore that, the implementer reported the tests below as conflicting with this item, and the " +
            "tests were changed for them. Those changes stay, including the fixture and helper changes they needed: " +
            "keep them while fixing the problem above, and don't undo one for a review finding unless the finding " +
            "names it and says what to do instead.\n" + reports.map { "- \($0)" }.joined(separator: "\n")
    }

    /// The findings of earlier review rounds of these tests, which later rounds must not undo.
    static func earlierRounds(_ rounds: [[String]]) -> String {
        guard !rounds.isEmpty else { return "" }
        let listed = rounds.enumerated().map { index, findings in
            "Round \(index + 1):\n" + findings.map { "- \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n")
        return "\n\nEarlier reviews of these tests found the problems below, and the tests were changed for them. " +
            "They stay fixed: don't bring back anything they asked you to remove or change, unless the problem " +
            "above asks for it.\n\(listed)"
    }

    static func testInstructions(for task: AgentTask, forOwner: Bool = false) -> String {
        let suite = task.spec.testTarget
        let feature = task.leafTestLayout == .feature
        let placement = feature ? featurePlacement(for: task) : """
            Write acceptance tests for the work item below in \(task.testFolder)/\(suite).swift, at least one test per \
            acceptance criterion, in a test suite named exactly \(suite) (a Swift Testing `@Suite struct \(suite)`, or \
            an `XCTestCase` subclass named \(suite) if the test target uses XCTest).
            """
        let writeScope = feature ? featureWriteScope(for: task)
            : "Your tests and their helpers go under \(task.testFolder)/ only. The one exception is a shared " +
                "test helper or fake that a criterion or your tests need elsewhere in " +
                "\(task.updatableTestAreas.joined(separator: ", ")). Add it there and list it in updatedTests: " +
                "the implementer may not write test files."
        let helperNaming = feature ? "" : """
            Name any other file you add there after the suite (e.g. \(suite)Support.swift): \
            files in one test target need unique names, even in different folders.
            """
        return """
        \(placement) The code it tests may not exist yet \
        or lack the needed API: your tests define that API, so start the file with a short comment describing it. \
        Read the existing code to reuse what's there. Test behaviour users can observe through that API, \
        never the source text. \(Self.sourceOnlyCriteriaRule) Don't depend on timing: no fixed sleeps to make work overlap or finish, and no \
        assumptions about the order or batching of concurrent work unless a criterion is about it; wait for \
        explicit signals with a timeout instead. Other work will change timing and scheduling later, and \
        your tests must still hold. Test lasting behaviour, not this item's scope: never pin files by checksum \
        or assert that unrelated files stay unchanged, because that blocks every later change to them. \
        \(writeScope) The one exception: where a criterion of \
        this item deliberately changes behaviour another work item's existing test checks, update that test with \
        the smallest change that makes it expect the new behaviour (never delete it or loosen it beyond that), \
        and list its file in updatedTests. A reviewer checks every such change against the criteria or the explicit \
        approvals below. Where no criterion asks for the change and the test is not approved, leave the other test \
        alone and ask a question instead. \(Self.otherTestsRule)\(Self.approvedTests(task.approvedTestUpdates, forOwner: forOwner)) \
        \(helperNaming)
        """
    }

    static let testHelperRules = """
        The tests must also compile once the real API exists: other test files share the \
        same test target, so make helper types and functions `private` or nest them in the suite, and qualify a \
        name with its module when more than one imported module declares it (e.g. a type that Testing also has). \
        Call a static helper from inside a test as `Self.helper(…)`, or it won't compile.
        """

    static func proofInstructions(for task: AgentTask) -> String {
        """
        Also include acceptanceCriterionProofs: [{"node": "\(task.spec.id)", "criterion": 1, "tests": ["Suite.testName"]}]. \
        Map each acceptance criterion (1-based) to the tests that prove it. Where your tests also prove a \
        parent's criterion, include a proof with that parent's work-node ID and criterion number. \
        Do not invent tests or claim coverage for source-only criteria.
        """
    }

    /// The instructions for one run.
    public static func prompt(for task: AgentTask) -> String {
        let suite = task.spec.testTarget
        let feature = task.leafTestLayout == .feature
        let keptScope = feature
            ? "new files under \(task.testArea) and your own earlier recorded files"
            : "\(task.testFolder)/"
        let takenPaths = task.takenTestPaths.map {
            "\n\($0) is taken by landed work; choose another file name and leave the landed file unchanged."
        }.joined()
        let integration = task.spec.integration ? """

            This is an integration item. Its tests drive the siblings' landed work together through public entry \
            points, rather than retesting each child. Test the combined observations in this item's criteria. \
            These tests may already pass: do not invent tests just to make them fail.

            """ : ""
        let failureRule = task.spec.integration
            ? "Tests of combined behaviour may already pass against the siblings' landed work."
            : "Tests of new behaviour should fail against the placeholders, for the reason the test names."
        let draftFailureRule = task.spec.integration
            ? "check that the tests prove the combined observations even if they already pass"
            : "check that each failing test fails because the work item isn't built yet"
        // Set when earlier work came back: an implementer's broken-test report, compiler errors or a failed attempt.
        let feedback = task.previousFailure.map {
            let instructions = "\n\nEarlier work on this item ran into the problem below. If \(feature ? task.testArea : task.testFolder + "/") already holds your " +
            "earlier tests, they are the ones it is about: edit them there rather than starting over. If it lies " +
            "in the acceptance tests, fix it with the smallest change that does, and leave the rest of the tests " +
            "as they are: every line you rewrite risks a new mistake. A report may name several tests: fix each " +
            "one, and where the cause is shared (a fixture or helper that relies on behaviour this item changes), " +
            "check the other tests using it too. Run them again before finishing:\n\($0)"
            return instructions + earlierBrokenTests(task.earlierBrokenTests)
                + earlierRounds(task.earlierTestReviews)
        } ?? ""
        let draftFiles = task.unfinishedWork.prefix(40).joined(separator: ", ") + (task.unfinishedWork.count > 40 ? ", …" : "")
        let draftCheck = task.draftCheck.map {
            " The harness already built and ran \(suite) on the draft, so you don't need to start by doing that:\n\($0)\n"
        } ?? ""
        let draft = task.unfinishedWork.isEmpty ? "" : """


            An earlier test-author run on this item stopped before finishing (it may have run out of time). Its \
            draft is back in your working copy, uncommitted: \(draftFiles). Continue from it instead of starting \
            over: keep what is right, add what is missing and fix the rest. Where it changed other work's tests, keep \
            only the changes a criterion of this item asks for or an approved test needs for this ticket's change, \
            undo the others, and list the kept ones in updatedTests.\
            \(draftCheck) Make one bounded pass: fix what doesn't compile and helpers that don't work, \
            \(draftFailureRule), then write the report and stop. Time is limited: \
            build and run only your suite, and don't start over.
            """
        return """
        You are the test author agent in an agent harness. \(task.context)
        The work item is \(task.identity.displayName).
        \(integration)

        \(testInstructions(for: task)) \
        Build and run your suite before finishing, as the repo's instructions say (only your suite, not every \
        test). Where the API your tests expect doesn't exist yet, add placeholders for it so they build: \
        declarations with the smallest body that compiles, returning empty or default values, never fatalError \
        or anything else that crashes the test run. The harness throws away everything you change outside \
        \(keptScope) except the permitted other tests listed in updatedTests before your tests are committed, \
        so placeholders never reach the implementer. Every \
        test must compile. \(failureRule) Your own helpers, fakes and renderers must work: when a test relies on one (say, it reads text \
        from a rendered view), check it once against something that already exists, because a broken helper \
        stops the implementer later and only you can fix it. Don't implement the work item, and stop after a few \
        rounds of building and fixing. For experiments, use the writable scratch folder at \
        \(task.scratchDirectory.path) instead of /tmp. \(RolePrompt.unattendedPathRule) \
        \(testHelperRules) \
        \(RolePrompt.noScreenCaptureRule)\(feedback)\(draft)\(takenPaths)

        \(RolePrompt.guessingRules(task.guesswork, repositoryConventions: true)) Report them in \(AgentReportFile.name) at the top of your \
        working directory, as {"questions": [string or {"question": string, "suggestion": string}], \
        "assumptions": [string], "expectedAPI": [string], "updatedTests": [string]}. \
        List the public production symbols and signatures your tests expect in expectedAPI, and the \
        repository-relative paths of other work's test files you updated in updatedTests (anything else you \
        change outside \(task.testFolder)/ is thrown away). \
        \(proofInstructions(for: task)) \
        \(RolePrompt.stopRule(task.guesswork, stop: "write only that report and no tests", proceed: "write the tests"))

        \(RolePrompt.dataBlock(task.spec))\(RolePrompt.answersBlock(task.clarifications))
        \(RolePrompt.contextBlock(task.agentContext, includeComments: true))
        """
    }
}
