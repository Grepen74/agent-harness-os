import AgentOSCore
import Foundation

struct ClaudeCodeRunSettings {
    private let document: [String: Any]
    let sourceArguments: [String]

    init(request: AgentRuntimeRequest, environment: [String: String]) throws {
        let hosts = request.network.hostPatterns
        guard !hosts.isEmpty else {
            document = ["permissions": ["deny": ["WebFetch"]]]
            sourceArguments = []
            return
        }

        let environment = ProcessRunner.toolEnvironment(adding: environment)
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        let userConfig = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
            ?? home.appending(path: ".claude")
        let projectConfig = request.workingDirectory.appending(path: ".claude")
        let sources = try [
            userConfig.appending(path: "settings.json"),
            projectConfig.appending(path: "settings.json"),
            projectConfig.appending(path: "settings.local.json"),
        ].map(Self.read)
        let approvals = sources.flatMap { source in
            ((source["permissions"] as? [String: Any])?["allow"] as? [Any] ?? []).compactMap { $0 as? String }
        }
        let inheritedFetchRules = approvals.filter(Self.isFetchRule)
        let roleRules = hosts.map { "WebFetch(domain:\($0))" }
        let inheritedHosts = inheritedFetchRules.compactMap(Self.exactFetchHost)
        if inheritedHosts.count == inheritedFetchRules.count {
            // Deny inherited approvals outside the role without changing where Claude reads its settings.
            let denials = zip(inheritedFetchRules, inheritedHosts).compactMap { rule, host in
                request.network.allows(host: host) ? nil : rule
            }
            document = ["permissions": [
                "allow": roleRules, "deny": denials, "defaultMode": "dontAsk",
            ]]
            sourceArguments = ["--permission-mode", "dontAsk"]
        } else {
            // A broad inherited grant can't be denied without also masking role hosts. Copy the editable
            // sources without their WebFetch grants, retaining other permissions, hooks and settings.
            var settings = sources.reduce([:], Self.merge)
            var permissions = settings["permissions"] as? [String: Any] ?? [:]
            permissions["allow"] = approvals.filter { !Self.isFetchRule($0) } + roleRules
            permissions["defaultMode"] = "dontAsk"
            settings["permissions"] = permissions
            document = settings
            sourceArguments = ["--setting-sources", "", "--permission-mode", "dontAsk"]
        }
    }

    func write(to url: URL, guardHook: [String: String]? = nil) throws {
        let settings = guardHook.map {
            Self.merge(document, ["hooks": ["PreToolUse": [["hooks": [$0]]]]])
        } ?? document
        try JSONSerialization.data(withJSONObject: settings).write(to: url, options: .atomic)
    }

    private static func isFetchRule(_ rule: String) -> Bool {
        rule.prefix { $0 != "(" }.trimmingCharacters(in: .whitespacesAndNewlines) == "WebFetch"
    }

    private static func exactFetchHost(_ rule: String) -> String? {
        let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "WebFetch(domain:"
        guard rule.hasPrefix(prefix), rule.hasSuffix(")") else { return nil }
        let host = String(rule.dropFirst(prefix.count).dropLast())
        guard !host.contains("*"), (try? AgentNetworkAccess(validatingHosts: [host])) != nil else { return nil }
        return host
    }

    private static func read(_ url: URL) throws -> [String: Any] {
        do {
            guard let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
                throw AgentFailure("Expected a JSON object in Claude Code settings at \(url.path).")
            }
            return settings
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    private static func merge(_ earlier: [String: Any], _ later: [String: Any]) -> [String: Any] {
        earlier.merging(later) { first, second in
            if let first = first as? [String: Any], let second = second as? [String: Any] {
                return merge(first, second)
            }
            if let first = first as? [Any], let second = second as? [Any] {
                return first + second
            }
            return second
        }
    }
}
