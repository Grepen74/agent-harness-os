import AgentOSCore
import Foundation

enum MCPConfigFile {
    static func home(in environment: [String: String]) -> URL {
        if let path = environment["HOME"], !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func read(_ file: URL) -> [String: Any] {
        do {
            if let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] {
                return object
            }
            NSLog("Ignoring MCP config at %@: expected a JSON object.", file.path)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            NSLog("Could not read MCP config at %@ (error %ld).", file.path, (error as NSError).code)
        }
        return [:]
    }

    static func disabledNames(in servers: [String: Any]) -> [String] {
        let configured = servers.keys.sorted().compactMap { name -> ConfiguredMCPServer? in
            guard let entry = servers[name] as? [String: Any],
                  let command = entry["command"] as? String else { return nil }
            if let type = entry["type"] as? String, type != "stdio", type != "local" { return nil }
            return ConfiguredMCPServer(name: name, command: command, arguments: entry["args"] as? [String] ?? [])
        }
        return HarnessMCPPolicy.disabledServerNames(in: configured)
    }
}
