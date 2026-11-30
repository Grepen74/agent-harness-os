import Foundation

extension Reconciler {
    func declaredTestSuite(in files: [String], directory: URL) throws -> String {
        let suites = try files.filter { $0.hasSuffix(".swift") }.flatMap {
            SuiteTicketMarkers.declaredSuites(in: try String(contentsOf: directory.appending(path: $0), encoding: .utf8))
        }
        guard suites.count == 1, let suite = suites.first else {
            throw AgentFailure("Acceptance tests must declare exactly one suite; found \(suites.count).")
        }
        return suite
    }
}
