import AgentOSCore
import Foundation

extension GH_172Tests {
    // Pre-GH-172 wire schema, encoded independently of today's production encoder.
    // Hashes cover these historical bytes, not a re-encoding with any new fields.
    static func legacyRecords() throws -> [RecordedEvent] {
        let spec: [String: Any] = [
            "id": "legacy-172", "kind": "leaf", "title": "Legacy node", "intent": "Legacy workflow",
            "acceptanceCriteria": ["Legacy acceptance"], "touches": ["Engine"], "dependsOn": [],
            "profile": "simple-app",
        ]
        let reconciler: [String: Any] = ["reconciler": [:]]
        let human: [String: Any] = ["human": ["_0": "Morgan"]]
        let events: [([String: Any], [String: Any])] = [
            (reconciler, ["nodeCreated": ["spec": spec, "ticket": "OLD-172"]]),
            (human, ["gateOpened": ["_0": "breakdown"]]),
            (human, ["gateOpened": ["_0": "build"]]),
            (reconciler, ["phaseChanged": ["to": "ready"]]),
            (reconciler, ["humanReviewRequested": ["commit": "old-candidate"]]),
            (human, ["humanReviewApproved": ["commit": "old-candidate"]]),
            (reconciler, ["runStarted": ["run": "old-author", "role": "testAuthor"]]),
            (["agent": ["run": "old-author", "role": "testAuthor"]],
             ["runFinished": ["run": "old-author", "outcome": "tests"]]),
            (reconciler, ["agentCreditsRecorded": ["run": "old-author", "credits": 1.5]]),
            (reconciler, ["questionsRaised": ["role": "decomposer", "questions": ["Which format?"]]]),
            (reconciler, ["flagSet": ["_0": "needs input", "reason": "Which format?"]]),
            (["adapter": ["_0": "local"]], ["signalRejected": [
                "ticket": "OLD-172", "command": "retry", "reason": "Legacy rejected request",
            ]]),
            (reconciler, ["runStarted": ["run": "old-active", "role": "implementer"]]),
        ]
        var previousHash = RecordedEvent.genesisHash
        return try events.enumerated().map { position, entry in
            let event: [String: Any] = [
                "id": String(format: "00000000-0000-0000-0000-%012d", position + 1),
                "node": "legacy-172", "by": entry.0,
                "at": "2026-11-20T12:00:00Z", "kind": entry.1,
            ]
            var record: [String: Any] = ["position": position, "previousHash": previousHash, "event": event]
            previousHash = Hashing.sha256(try JSONSerialization.data(
                withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]))
            record["hash"] = previousHash
            return try Hashing.decoder().decode(RecordedEvent.self, from: JSONSerialization.data(withJSONObject: record))
        }
    }
}
