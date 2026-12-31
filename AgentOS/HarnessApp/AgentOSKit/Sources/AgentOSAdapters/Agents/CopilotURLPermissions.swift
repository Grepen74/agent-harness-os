import AgentOSCore
import Foundation

struct CopilotURLPermissions {
    let environment: [String: String]
    private let temporaryHome: URL?

    init(environment: [String: String]) throws {
        var launchEnvironment = environment
        // Prompt mode denies URLs that would require approval. Disable inherited automatic approvals.
        launchEnvironment["COPILOT_ALLOW_ALL"] = "false"
        launchEnvironment["COPILOT_ASSISTED_APPROVAL"] = "false"
        let settingsFile = CopilotCLI.defaultSettingsFile(ProcessRunner.toolEnvironment(adding: environment))
        let data: Data
        do {
            data = try Data(contentsOf: settingsFile)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            self.environment = launchEnvironment
            temporaryHome = nil
            return
        }
        guard var settings = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any] else {
            throw AgentFailure("Copilot URL permissions could not be configured: expected an object in \(settingsFile.path).")
        }
        guard settings.removeValue(forKey: "allowedUrls") != nil else {
            self.environment = launchEnvironment
            temporaryHome = nil
            return
        }

        // User settings are additive with --allow-url. Use a filtered copy without touching the user's file.
        let files = FileManager.default
        let originalHome = settingsFile.deletingLastPathComponent()
        let home = files.temporaryDirectory.appending(path: "agentos-copilot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for entry in try files.contentsOfDirectory(at: originalHome, includingPropertiesForKeys: nil)
                where entry.lastPathComponent != settingsFile.lastPathComponent {
                try files.createSymbolicLink(at: home.appending(path: entry.lastPathComponent), withDestinationURL: entry)
            }
            try JSONSerialization.data(withJSONObject: settings)
                .write(to: home.appending(path: settingsFile.lastPathComponent), options: .atomic)
        } catch {
            Self.cleanUp(home, log: nil)
            throw error
        }
        launchEnvironment["COPILOT_HOME"] = home.path
        self.environment = launchEnvironment
        temporaryHome = home
    }

    func cleanUp(log: URL?) {
        if let temporaryHome { Self.cleanUp(temporaryHome, log: log) }
    }

    private static func cleanUp(_ home: URL, log: URL?) {
        do { try FileManager.default.removeItem(at: home) }
        catch {
            let message = "Could not remove the temporary Copilot home at \(home.path): \(error)"
            if let log { AgentLog.append(message, to: log) } else { NSLog("%@", message) }
        }
    }
}
