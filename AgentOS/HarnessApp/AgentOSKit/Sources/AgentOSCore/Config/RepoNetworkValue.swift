import Foundation

/// Preserve even malformed role values so policy can refuse them without ignoring other roles.
indirect enum RepoNetworkValue: Codable, Equatable, Sendable {
    case string(String), array([Self]), object([String: Self]), number(Double), bool(Bool), null

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([Self].self) { self = .array(array) }
        else if let object = try? value.decode([String: Self].self) { self = .object(object) }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else { self = .number(try value.decode(Double.self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        case .number(let number): try value.encode(number)
        case .bool(let bool): try value.encode(bool)
        case .null: try value.encodeNil()
        }
    }

    var display: String {
        switch self {
        case .string(let string): String(reflecting: string)
        case .array(let array): "[\(array.map(\.display).joined(separator: ", "))]"
        case .object(let object):
            "{\(object.sorted { $0.key < $1.key }.map { "\(String(reflecting: $0.key)): \($0.value.display)" }.joined(separator: ", "))}"
        case .number(let number): String(number)
        case .bool(let bool): String(bool)
        case .null: "null"
        }
    }

    struct Refusal: Error, CustomStringConvertible {
        let description: String
    }

    func narrowing(_ limit: AgentNetworkAccess) throws(Refusal) -> AgentNetworkAccess {
        if self == .string("none") { return .none }
        guard case .array(let values) = self else {
            throw Refusal(description: "Expected none or a host list, got \(display).")
        }
        let hosts = try values.map { value throws(Refusal) in
            guard case .string(let host) = value else {
                throw Refusal(description: "Expected a host, got \(value.display).")
            }
            return host
        }
        let access: AgentNetworkAccess
        do {
            access = try AgentNetworkAccess(validatingHosts: hosts)
        } catch {
            throw Refusal(description: "Invalid host \(String(reflecting: error.host)).")
        }
        let uncovered = hosts.filter { !limit.covers($0) }
        guard uncovered.isEmpty else {
            throw Refusal(description: "Not covered by the harness: \(uncovered.joined(separator: ", ")).")
        }
        return access
    }
}
