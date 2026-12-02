extension Reconciler {
    /// Shared boundary for test-author updates and verification of their locks. A person's approval waives
    /// the naming criterion (checked in review), never the test-area or protected-path restrictions.
    func allowedOtherTestUpdates(_ files: [String], of node: NodeState) -> [String] {
        TestWriteScope.allowedOtherUpdates(files, recorded: node.recordedTests.map { Set($0.files) },
                                           ownFolder: workspace.testFolder(for: node.spec),
                                           areas: workspace.updatableTestAreas, protectedPaths: policy.protectedPaths)
    }
}
