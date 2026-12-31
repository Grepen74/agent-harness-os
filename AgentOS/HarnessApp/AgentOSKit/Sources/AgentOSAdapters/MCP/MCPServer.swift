import AgentOSCore
import CoreFoundation
import Foundation

/// One repository over MCP's newline-delimited stdio transport.
public struct MCPServer: Sendable {
    private let tools: MCPWorkTools
    private static let protocolVersion = "2024-11-05"

    public init(repo: URL, harnessSettings: HarnessSettings = HarnessSettings()) {
        tools = MCPWorkTools(repo: repo, harnessSettings: harnessSettings)
    }

    public func serve() async throws {
        while let line = readLine() {
            guard let response = await response(to: line) else { continue }
            var bytes = try JSONSerialization.data(withJSONObject: response)
            bytes.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: bytes)
        }
    }

    private func response(to line: String) async -> [String: Any]? {
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed)
        } catch {
            return Self.error(-32700, "Parse error")
        }
        guard let request = value as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else {
            return Self.error(-32600, "Invalid Request")
        }
        // Notifications, including notifications/initialized, have no response.
        guard let id = request["id"] else { return nil }
        let numericID = (id as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false
        guard id is String || numericID || id is NSNull else {
            return Self.error(-32600, "Invalid Request ID")
        }
        let result: [String: Any]
        switch method {
        case "initialize":
            result = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "agentos", "version": "1.0.0"],
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": MCPWorkTools.definitions]
        case "tools/call":
            guard let params = request["params"] as? [String: Any], let name = params["name"] as? String,
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return Self.error(-32602, "Expected a tool name and an arguments object", id: id)
            }
            do {
                let text = try await tools.call(name, arguments: params["arguments"] as? [String: Any] ?? [:])
                result = ["content": [["type": "text", "text": text]]]
            } catch {
                result = ["isError": true, "content": [["type": "text", "text": String(describing: error)]]]
            }
        default:
            return Self.error(-32601, "Method not found", id: id)
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(_ code: Int, _ message: String, id: Any = NSNull()) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}
