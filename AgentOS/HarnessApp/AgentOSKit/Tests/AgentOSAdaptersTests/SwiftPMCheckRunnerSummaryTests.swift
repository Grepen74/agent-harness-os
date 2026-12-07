import Testing
@testable import AgentOSAdapters

struct SwiftPMCheckRunnerSummaryTests {
    @Test func theSummaryNamesTheFailingTestNotAnArgumentThatMentionsAnError() {
        let log = """
        ◇ Test case passing 1 argument failure → "Sample.swift:42:7: error: cannot convert Quantity to DisplayValue" to ownerPromptIncludesThePreviousFailure(_:) started.
        ✔ Test ownerPromptIncludesThePreviousFailure(_:) with 1 test case passed after 0.1 seconds.
        ✘ Test aLargeLog() recorded an issue at /Users/me/repo/Tests/RunningAgentsTests.swift:53:9: Expectation failed: x
        ✘ Test run with 2 tests in 1 suite failed after 1 seconds with 1 issue.
        """
        #expect(SwiftPMCheckRunner.summarize(log) == "RunningAgentsTests.swift:53:9: Expectation failed: x")
    }

    @Test func aCompileErrorIsStillTheSummary() {
        let log = """
        /Users/me/repo/Sources/Feature.swift:10:3: error: cannot find 'x' in scope
        error: fatalError
        """
        #expect(SwiftPMCheckRunner.summarize(log) == "Feature.swift:10:3: error: cannot find 'x' in scope")
    }
}
