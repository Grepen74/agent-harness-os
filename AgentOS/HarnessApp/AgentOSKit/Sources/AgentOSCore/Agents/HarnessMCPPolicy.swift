public struct ConfiguredMCPServer: Sendable {
    public let name: String
    public let command: String
    public let arguments: [String]

    public init(name: String, command: String, arguments: [String]) {
        self.name = name
        self.command = command
        self.arguments = arguments
    }
}

public enum HarnessMCPPolicy {
    public static let runEnvironmentKey = "AGENTOS_RUN"

    public static func disabledServerNames(in servers: [ConfiguredMCPServer]) -> [String] {
        servers.filter {
            $0.command.split(separator: "/", omittingEmptySubsequences: false).last == "agentos"
                && $0.arguments.first == "mcp"
        }.map(\.name)
    }
}
