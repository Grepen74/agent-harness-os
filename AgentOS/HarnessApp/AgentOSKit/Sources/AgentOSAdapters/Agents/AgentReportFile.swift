import AgentOSCore
import Foundation

/// What an agent reports besides its work.
struct AgentReportFile {
    static let name = ".agentos-report.json"

    /// Reads and deletes the report the agent wrote in `directory`, so it is never committed.
    static func take(from directory: URL) throws -> AgentReport {
        let url = directory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return AgentReport() }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            return try JSONDecoder().decode(AgentReport.self, from: Data(contentsOf: url))
        } catch {
            throw AgentFailure("\(name) isn't a valid agent report JSON object: \(error)")
        }
    }
}
