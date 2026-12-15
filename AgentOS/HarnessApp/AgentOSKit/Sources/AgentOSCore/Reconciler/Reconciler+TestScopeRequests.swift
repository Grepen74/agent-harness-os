extension Reconciler {
    /// An implementer's scope request for files in the updatable test areas only, as a report for the test author.
    /// The implementer may never write tests there, so a person's permission couldn't take effect; the test author
    /// can add or update such a file with the tests. Nil when the request names any other path.
    func testAuthorsScopeRequest(_ request: ScopeRequest) -> BrokenTestReport? {
        let paths = request.paths.map { path in
            var path = path
            while path.hasPrefix("./") { path.removeFirst(2) }
            return path
        }
        guard let first = paths.first, paths.allSatisfy(workspace.isInUpdatableTestArea) else { return nil }
        return BrokenTestReport(testName: first, reason: "The tests need \(paths.joined(separator: ", ")), in the "
            + "test area where only the test author may write. Add or fix it with the tests and list it in "
            + "updatedTests. \(request.reason)")
    }
}
