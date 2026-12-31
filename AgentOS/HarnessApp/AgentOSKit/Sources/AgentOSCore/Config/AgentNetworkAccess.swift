import Darwin
import Foundation

public enum AgentNetworkAccess: Codable, Equatable, Sendable {
    case none
    case hosts([String])

    public static var roles: [AgentRole] { AgentRole.allCases.filter { $0 != .verifier } }

    public var hostList: String {
        switch self {
        case .none: ""
        case .hosts(let hosts): hosts.joined(separator: ", ")
        }
    }

    public var hostPatterns: [String] {
        guard case .hosts(let hosts) = self else { return [] }
        return hosts.filter(Self.isHostPattern).map { $0.lowercased() }
    }

    public struct InvalidHost: LocalizedError {
        public let host: String
        public var errorDescription: String? {
            "Invalid host “\(host)”. Enter a host without a scheme, port or path; use *.example.com for subdomains."
        }
    }

    public init(validatingHosts hosts: [String]) throws(InvalidHost) {
        for host in hosts where !Self.isHostPattern(host) {
            throw InvalidHost(host: host)
        }
        self = hosts.isEmpty ? .none : .hosts(hosts.map { $0.lowercased() })
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if (try? value.decode(String.self)) == "none" {
            self = .none
        } else {
            let hosts = try value.decode([String].self)
            self = try Self(validatingHosts: hosts)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .none: try value.encode("none")
        case .hosts(let hosts): try value.encode(hosts)
        }
    }

    public func allows(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false) else { return false }
        return allows(host: host)
    }

    public func allows(host: String) -> Bool {
        guard !host.hasPrefix("*.") else { return false }
        return covers(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host)
    }

    /// A wildcard can cover a narrower wildcard as well as an individual subdomain.
    func covers(_ pattern: String) -> Bool {
        guard case .hosts(let hosts) = self, Self.isHostPattern(pattern) else { return false }
        let pattern = pattern.lowercased()
        let name = pattern.hasPrefix("*.") ? String(pattern.dropFirst(2)) : pattern
        return hosts.contains { host in
            guard Self.isHostPattern(host) else { return false }
            let host = host.lowercased()
            return pattern == host || (host.hasPrefix("*.") && name.hasSuffix(host.dropFirst()))
        }
    }

    private static func isHostPattern(_ pattern: String) -> Bool {
        let wildcard = pattern.hasPrefix("*.")
        let host = wildcard ? String(pattern.dropFirst(2)) : pattern
        if !wildcard, host.hasPrefix("["), host.hasSuffix("]") {
            let address = String(host.dropFirst().dropLast())
            guard !address.utf8.contains(0) else { return false }
            var bytes = in6_addr()
            return inet_pton(AF_INET6, address, &bytes) == 1
        }
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                }
        }
    }
}
