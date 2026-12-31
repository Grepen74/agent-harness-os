import AgentOSCore
import Foundation

public protocol AgentToolHookAdapter {
    func toolCall(from input: Data) throws -> AgentToolCall
    func reply(denialReason: String?) throws -> Data
}

public struct AgentGuardRun: Codable, Sendable {
    public let id: RunID
    public let role: AgentRole
    public let mode: AgentGuardMode
    public let scope: AgentWriteScope
    public let liveLog: URL
    public let hitRecord: URL
    public let allowedNetworkHosts: [String]

    public init(id: RunID, role: AgentRole, mode: AgentGuardMode, scope: AgentWriteScope, liveLog: URL, hitRecord: URL,
                allowedNetworkHosts: [String] = []) {
        self.id = id
        self.role = role
        self.mode = mode
        self.scope = scope
        self.liveLog = liveLog
        self.hitRecord = hitRecord
        self.allowedNetworkHosts = allowedNetworkHosts
    }

    static func prepare(in storage: URL, id: RunID, role: AgentRole, mode: AgentGuardMode,
                        scope: AgentWriteScope, log: URL?, allowedNetworkHosts: [String]) throws -> (run: Self, manifest: URL) {
        let directory = storage.appending(path: "agent-guards/\(UUID().uuidString)", directoryHint: .isDirectory)
        let manifest = directory.appending(path: "run.json")
        let run = Self(id: id, role: role, mode: mode, scope: scope,
                       liveLog: log ?? directory.appending(path: "live.log"),
                       hitRecord: directory.appending(path: "hits.jsonl"), allowedNetworkHosts: allowedNetworkHosts)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(run).write(to: manifest, options: .atomic)
        return (run, manifest)
    }
}

public enum AgentGuardCommand {
    private final class AgentGuardBundleMarker: NSObject {}

    /// The CLI calls itself; the app embeds the helper and SwiftPM builds it alongside the test bundle.
    static var harnessExecutable: URL {
        let bundle = Bundle.main
        if let executable = bundle.executableURL, executable.lastPathComponent == "agentos" {
            return executable
        }
        if bundle.bundleURL.pathExtension == "app" {
            return bundle.url(forAuxiliaryExecutable: "agentos")
                ?? bundle.bundleURL.appending(path: "Contents/MacOS/agentos")
        }
        // Swift Testing loads the package test bundle into a separate host executable.
        return Bundle(for: AgentGuardBundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "agentos")
    }

    static func shellCommand(executable: URL, tool: String, manifest: URL) -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "\(quote(executable.path)) guard --tool \(tool) --run \(quote(manifest.path))"
    }

    public static func respond(to input: Data, using adapter: some AgentToolHookAdapter, run: AgentGuardRun) throws -> Data {
        guard run.mode != .off else { return try adapter.reply(denialReason: nil) }
        let call = try adapter.toolCall(from: input)
        let ruling = AgentGuardRule.evaluate(role: run.role, scope: run.scope, call: call,
                                             allowedNetworkHosts: run.allowedNetworkHosts)
        guard ruling.decision != .allow else { return try adapter.reply(denialReason: nil) }
        guard let rule = ruling.rule, let reason = ruling.reason else {
            throw AgentFailure("The agent guard returned a hit without a rule or reason.")
                }
        let decision: GuardHit.Decision = run.mode == .warn || ruling.decision == .warn ? .warn : .deny
        let target = ruling.target ?? call.command ?? call.kind.rawValue
        let hit = GuardHit(rule: rule, target: target, decision: decision, reason: reason)
        var record = try JSONEncoder().encode(hit)
        record.append(0x0A)
        try AgentLog.appendChecked(record, to: run.hitRecord)
        let displayTarget = target.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
        try AgentLog.appendChecked(Data("Guard \(decision.rawValue) [\(rule)] \(displayTarget)\n".utf8), to: run.liveLog)
        return try adapter.reply(denialReason: decision == .deny ? reason : nil)
    }

    public static func readHits(at url: URL) throws -> [AgentGuardHit] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        let decoder = JSONDecoder()
        return try data.split(separator: 0x0A).map { try decoder.decode(AgentGuardHit.self, from: $0) }
    }
}
