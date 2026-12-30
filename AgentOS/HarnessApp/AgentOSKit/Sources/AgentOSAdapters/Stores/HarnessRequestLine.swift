import AgentOSCore
import Foundation

enum HarnessRequestLine {
    enum PeerIdentity: Sendable {
        case verified(String)
        case rejected(String)
    }

    private struct Envelope: Decodable {
        let version: Int
        let id: UUID
        let actor: Participant
        let command: Command

        struct Command: Decodable {
            let name: String
        }
    }

    static func reply(to line: Data, from identity: PeerIdentity, using handler: HarnessRequestHandler) async throws -> Data {
        let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        let id = (object?["id"] as? String).flatMap(UUID.init(uuidString:))
        if case .rejected(let reason) = identity { return try reject(reason, id: id) }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: line),
              let command = object?["command"] as? [String: Any],
              let arguments = command["arguments"] else {
            return try reject("Invalid request: expected a version, UUID, command name and arguments, and actor.", id: id)
        }
        // Verify every request before it can reach the handler's replay cache.
        guard case .verified(let login) = identity, envelope.actor == .human(login) else {
            return try reject("The request actor must match the peer's login name.", id: envelope.id)
        }
        let payload = try JSONSerialization.data(withJSONObject: arguments, options: .fragmentsAllowed)
        let request = HarnessRequest(version: envelope.version, id: envelope.id,
                                     command: .named(envelope.command.name, arguments: payload), actor: .human(login))
        let reply = await handler.handle(request)
        switch reply.outcome {
        case .result(let bytes):
            guard let result = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed) else {
                return try reject("The command did not return a valid JSON result.", id: reply.id)
            }
            return try encode(["id": reply.id.uuidString, "result": result])
        case .rejected(let reason):
            return try reject(reason, id: reply.id)
        }
    }

    static func reject(_ reason: String, id: UUID? = nil) throws -> Data {
        try encode(["id": id?.uuidString as Any? ?? NSNull(), "rejection": ["reason": reason]])
    }

    private static func encode(_ object: [String: Any]) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        bytes.append(0x0A)
        return bytes
    }
}
