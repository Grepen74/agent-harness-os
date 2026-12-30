import Foundation

enum ClaudeCodeMCPConfig {
    static func filtered(in directory: URL, environment: [String: String]) throws -> URL? {
        let home = MCPConfigFile.home(in: environment)
        let customDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap {
            $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
        }
        let userConfig = MCPConfigFile.read((customDirectory ?? home).appending(path: ".claude.json"))
        let projects = userConfig["projects"] as? [String: [String: Any]] ?? [:]
        let project = projects[directory.resolvingSymlinksInPath().path] ?? projects[directory.path] ?? [:]
        let projectServers = servers(in: MCPConfigFile.read(directory.appending(path: ".mcp.json")))

        var effective = servers(in: userConfig)
        let localServers = servers(in: project)
        guard [effective, projectServers, localServers].contains(where: {
            !MCPConfigFile.disabledNames(in: $0).isEmpty
        }) else { return nil }

        // Strict mode takes explicitly supplied servers, so keep project MCP approval checks here.
        let settings = [
            project,
            MCPConfigFile.read((customDirectory ?? home.appending(path: ".claude")).appending(path: "settings.json")),
            MCPConfigFile.read(directory.appending(path: ".claude/settings.json")),
            MCPConfigFile.read(directory.appending(path: ".claude/settings.local.json")),
        ]
        let allowed = Set(settings.flatMap { $0["enabledMcpjsonServers"] as? [String] ?? [] })
        let denied = Set(settings.flatMap { $0["disabledMcpjsonServers"] as? [String] ?? [] })
        let allowAll = settings.compactMap { $0["enableAllProjectMcpServers"] as? Bool }.last ?? false
        effective.merge(projectServers.filter { name, _ in
            !denied.contains(name) && (allowAll || allowed.contains(name))
        }) { _, project in project }
        effective.merge(localServers) { _, local in local }
        let disabled = MCPConfigFile.disabledNames(in: effective) + (project["disabledMcpServers"] as? [String] ?? [])
        for name in disabled { effective.removeValue(forKey: name) }

        // Configs can contain credentials. Keep the filtered copy out of argv and in a private directory.
        let data = try JSONSerialization.data(withJSONObject: ["mcpServers": effective])
        let folder = FileManager.default.temporaryDirectory.appending(path: "agentos-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appending(path: "mcp.json")
        do {
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            remove(file)
            throw error
        }
    }

    static func remove(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        } catch {
            NSLog("Could not remove the Claude Code run's filtered MCP config: %@", error.localizedDescription)
        }
    }

    private static func servers(in config: [String: Any]) -> [String: Any] {
        config["mcpServers"] as? [String: Any] ?? [:]
    }
}
