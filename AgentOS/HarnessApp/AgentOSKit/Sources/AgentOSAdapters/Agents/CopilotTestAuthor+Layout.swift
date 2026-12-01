import AgentOSCore

extension CopilotTestAuthor {
    static func featurePlacement(for task: AgentTask) -> String {
        """
        Write acceptance tests for the work item below as new files in a feature folder under \(task.testArea). \
        Reuse an existing folder that fits the behaviour; create a new folder only when no existing folder fits. \
        Folder names describe behaviour, contain no ticket keys, and must not end in Tests. \
        Write one suite named after the behaviour; its suite name must end in Tests. \
        The suite must be declared in <Suite>.swift. Helpers go only in files named after the suite, \
        e.g. <Suite>Support.swift, and must be private or nested in the suite. \
        Add no shared hooks or shared extensions that other tests could pick up. \
        The suite must carry exactly one ticket marker using the same marker convention as the target's existing tests: \
        @Suite(.ticket("\(task.identity.ticketKey)")) for the trait form, or \
        // Ticket: \(task.identity.ticketKey) directly above the suite declaration for the comment form. \
        Use the comment form for XCTest. When there are no existing tests and the target uses Swift Testing, \
        use the trait form. Write at least one test per acceptance criterion.
        """
    }

    static func featureWriteScope(for task: AgentTask) -> String {
        """
        Your tests and helpers must be new files under \(task.testArea), except that you may edit or delete \
        your own earlier recorded files: \(task.recordedTestFiles.joined(separator: ", ")). \
        Keep the earlier tests and fix them in place when they come back.
        """
    }
}
