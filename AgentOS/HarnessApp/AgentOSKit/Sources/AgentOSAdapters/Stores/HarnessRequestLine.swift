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

    static func encode(_ request: HarnessRequest) throws -> Data {
        guard case .named(let name, let arguments) = request.command else {
            throw HarnessRequestClient.Failure.unnamedCommand
        }
        return try encode([
            "version": request.version,
            "id": request.id.uuidString,
            "actor": JSONSerialization.jsonObject(with: JSONEncoder().encode(request.actor)),
            "command": [
                "name": name,
                "arguments": JSONSerialization.jsonObject(with: arguments, options: .fragmentsAllowed),
            ],
        ])
    }

    static func decodeReply(_ line: Data, matching id: UUID) throws -> HarnessReply? {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let replyID = (object["id"] as? String).flatMap(UUID.init(uuidString:)) else {
            throw HarnessRequestClient.Failure.invalidReply
        }
        guard replyID == id else { return nil }
        let outcome: HarnessReply.Outcome
        switch (object["result"], object["rejection"]) {
        case (let result?, nil):
            outcome = .result(try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed, .sortedKeys]))
        case (nil, let rejection as [String: Any]):
            guard let reason = rejection["reason"] as? String else { throw HarnessRequestClient.Failure.invalidReply }
            outcome = .rejected(reason)
        default:
            throw HarnessRequestClient.Failure.invalidReply
        }
        return HarnessReply(id: replyID, outcome: outcome)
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
