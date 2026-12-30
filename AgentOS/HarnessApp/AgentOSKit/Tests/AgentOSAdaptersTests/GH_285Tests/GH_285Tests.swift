// API contract: HarnessRequest.Command.changeSettings carries typed edits with a based-on and proposed value.
// HarnessRequestHandler handles the request and exposes the current HarnessSettings; HarnessReply echoes the ID.
// EventKind.settingsChanged records named old/new values or a name-only secret marker, which LedgerPane displays.
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_285Tests {
    @Test func aSettingsRequestCarriesItsEditAndBasisAndTheReplyEchoesItsID() async throws {
        let ledger = try Ledger()
        let handler = Self.handler(ledger)
        let original = Self.request([.maxAttempts(from: 3, to: 9)])

        let request = try JSONDecoder().decode(HarnessRequest.self, from: JSONEncoder().encode(original))
        #expect(request.id == original.id)
        #expect(request.command == .changeSettings([.maxAttempts(from: 3, to: 9)]))
        let reply = try await Self.send(request, to: handler)

        #expect(reply.id == original.id)
        Self.expectAccepted(reply)
        var expected = Self.initialSettings
        expected.maxAttempts = 9
        #expect(await handler.currentSettings() == expected)
    }

    @Test func aStaleFieldRejectsTheWholeEditAndNamesTheConflictingSetting() async throws {
        let ledger = try Ledger()
        var current = Self.initialSettings
        current.maxAttempts = 5 // The request was drafted when it was 3.
        let handler = Self.handler(ledger, settings: current)
        let request = Self.request([.maxParallelAgents(from: 2, to: 7), .maxAttempts(from: 3, to: 9)])

        let reason = try Self.rejection(try await Self.send(request, to: handler), for: request)

        #expect(Self.names("Max attempts per leaf", key: "maxAttempts", in: reason), "Rejected for: \(reason)")
        #expect(await handler.currentSettings() == current, "Even the matching edit must not be written.")
        #expect(Self.settingsAudits(await ledger.allRecords()).isEmpty)
    }

    @Test func aStaleReviewerCommandRejectsTheWholeEditWithoutRevealingSecretValues() async throws {
        let ledger = try Ledger()
        var current = Self.initialSettings
        let currentMarker = "fixtureJadeMarker"
        current.review.reviewer.command = "review-tool --token \(currentMarker)"
        let handler = Self.handler(ledger, settings: current)
        let request = Self.request([
            .maxParallelAgents(from: 2, to: 7),
            .reviewerCommand(from: Self.oldCommand, to: Self.newCommand),
        ])

        let reason = try Self.rejection(try await Self.send(request, to: handler), for: request)

        #expect(Self.names("Reviewer command", key: "review.reviewer.command", in: reason))
        for marker in [Self.oldMarker, Self.newMarker, currentMarker] {
            #expect(!reason.localizedCaseInsensitiveContains(marker), "The rejection must not reveal secret values.")
        }
        #expect(await handler.currentSettings() == current, "Even the matching edit must not be written.")
        #expect(Self.settingsAudits(await ledger.allRecords()).isEmpty)
    }

    @Test func editsToDifferentSettingsDoNotInvalidateEachOther() async throws {
        let ledger = try Ledger()
        let handler = Self.handler(ledger)
        let attempts = Self.request([.maxAttempts(from: 3, to: 10)])
        let parallel = Self.request([.maxParallelAgents(from: 2, to: 8)], person: "Robin Chen")

        Self.expectAccepted(try await Self.send(attempts, to: handler))
        Self.expectAccepted(try await Self.send(parallel, to: handler))

        var expected = Self.initialSettings
        expected.maxAttempts = 10
        expected.maxParallelAgents = 8
        #expect(await handler.currentSettings() == expected)
    }

    @Test(arguments: [
        LimitViolation(edit: .maxAttempts(from: 3, to: 0), name: "Max attempts per leaf", key: "maxAttempts", range: 1...10),
        LimitViolation(edit: .maxAttempts(from: 3, to: 11), name: "Max attempts per leaf", key: "maxAttempts", range: 1...10),
        LimitViolation(edit: .maxParallelAgents(from: 2, to: 0), name: "Max parallel agents", key: "maxParallelAgents", range: 1...8),
        LimitViolation(edit: .maxParallelAgents(from: 2, to: 9), name: "Max parallel agents", key: "maxParallelAgents", range: 1...8),
        LimitViolation(edit: .maxReworks(from: 3, to: 11), name: "Max reworks per leaf", key: "maxReworks", range: 1...10),
        LimitViolation(edit: .maxAgentRuns(from: 12, to: 1), name: "Max agent runs per ticket", key: "maxAgentRuns", range: 2...50),
    ])
    func outOfRangeValuesNameTheSettingAndItsAllowedRangeAndChangeNothing(_ violation: LimitViolation) async throws {
        let ledger = try Ledger()
        let handler = Self.handler(ledger)
        let request = Self.request([.landingBatchSize(from: 4, to: 6), violation.edit])

        let reason = try Self.rejection(try await Self.send(request, to: handler), for: request)

        #expect(Self.names(violation.name, key: violation.key, in: reason), "Rejected for: \(reason)")
        let bounds = "\(violation.range.lowerBound)\\D+\(violation.range.upperBound)"
        #expect(reason.range(of: "(?<!\\d)\(bounds)(?!\\d)", options: .regularExpression) != nil,
                "Expected the allowed range \(violation.range) in: \(reason)")
        #expect(await handler.currentSettings() == Self.initialSettings, "The valid companion edit must not be written.")
        #expect(Self.settingsAudits(await ledger.allRecords()).isEmpty)
    }

    @Test func theLedgerRecordsThePersonAndEachOldAndNewValueButNeitherSecretValue() async throws {
        let store = InMemoryLedgerStore()
        let ledger = try Ledger(store: store)
        let handler = Self.handler(ledger)
        let request = Self.request([
            .maxAttempts(from: 3, to: 9),
            .maxParallelAgents(from: 2, to: 7),
            .reviewerCommand(from: Self.oldCommand, to: Self.newCommand),
        ])
        let encoder = JSONEncoder()
        let encodedRequest = try encoder.encode(request)
        let clearJSON = try JSONSerialization.jsonObject(with: encodedRequest)
        let wrappedJSON = try JSONSerialization.jsonObject(with: encoder.encode(["request": encodedRequest]))
        for marker in [Self.oldMarker, Self.newMarker] {
            try #require(Self.containsSecret(marker, in: clearJSON))
            try #require(Self.containsSecret(marker, in: wrappedJSON))
        }

        Self.expectAccepted(try await Self.send(request, to: handler))

        let records = store.loadAll()
        let audits = Self.settingsAudits(records)
        try #require(audits.count == 1, "Expected one stored settings-change record.")
        let audit = try #require(audits.first)
        #expect(audit.id == request.id)
        #expect(audit.by == .human(Self.person))
        #expect(audit.changes.count == Self.auditChanges.count)
        for change in Self.auditChanges {
            #expect(audit.changes.contains(change), "Missing audit entry for \(change).")
        }
        #expect(await handler.currentSettings().review.reviewer.command == Self.newCommand,
                "The secret edit is applied, not silently discarded.")

        // Check every record, including any separate request replay data, rather than just the audit summary.
        for record in records {
            let json = try JSONSerialization.jsonObject(with: encoder.encode(record))
            for marker in [Self.oldMarker, Self.newMarker] {
                #expect(!Self.containsSecret(marker, in: json), "A secret appeared in a stored ledger record.")
            }
        }
    }

    @MainActor @Test func theLedgerPaneShowsThePersonAndValueTransitionsAndOnlyMarksTheSecretAsChanged() async throws {
        let ledger = try Ledger()
        let model = HarnessViewModel()
        let size = CGSize(width: 1100, height: 650)
        try await ledger.append([
            LedgerEvent(node: nil, by: .human("Control Operator"),
                        kind: .safeStopChanged(reason: "Fixture completed")),
        ])
        await model.refreshLedger(from: ledger)
        let reference = try RenderedUI.text(of: LedgerPane().environment(model), size: size)
        try #require(RenderedUI.shows("Fixture completed", in: reference), "The renderer must read an existing ledger row.")

        try await ledger.append([
            LedgerEvent(node: nil, by: .human(Self.person),
                        kind: .settingsChanged(requestID: UUID(), changes: Self.auditChanges)),
        ])
        await model.refreshLedger(from: ledger)
        let text = try RenderedUI.text(of: LedgerPane().environment(model), size: size)
        let lines = text.components(separatedBy: .newlines)

        #expect(RenderedUI.shows(Self.person, in: text))
        for (name, key, before, after) in [
            ("Max attempts per leaf", "maxAttempts", 3, 9),
            ("Max parallel agents", "maxParallelAgents", 2, 7),
        ] {
            #expect(lines.contains { line in
                (RenderedUI.shows(name, in: line) || RenderedUI.shows(key, in: line))
                    && line.range(of: "(?<!\\d)\(before)\\D+\(after)(?!\\d)", options: .regularExpression) != nil
            }, "Expected \(name) to show \(before) followed by \(after) in:\n\(text)")
        }
        #expect(lines.contains { line in
            (RenderedUI.shows("Reviewer command", in: line) || RenderedUI.shows("review.reviewer.command", in: line))
                && RenderedUI.shows("changed", in: line)
        }, "Expected Reviewer command to be marked as changed in:\n\(text)")
        #expect(!RenderedUI.shows(Self.oldMarker, in: text))
        #expect(!RenderedUI.shows(Self.newMarker, in: text))
    }

    struct LimitViolation: Sendable {
        let edit: HarnessSettingEdit
        let name: String
        let key: String
        let range: ClosedRange<Int>
    }
}

private extension GH_285Tests {
    static let person = "Avery Morgan"
    static let oldMarker = "fixtureCobaltMarker"
    static let newMarker = "fixtureAmberMarker"
    static let oldCommand = "review-tool --token \(oldMarker)"
    static let newCommand = "review-tool --token \(newMarker)"

    static var initialSettings: HarnessSettings {
        var settings = HarnessSettings()
        settings.maxAttempts = 3
        settings.maxParallelAgents = 2
        settings.maxReworks = 3
        settings.maxAgentRuns = 12
        settings.landingBatchSize = 4
        settings.review.reviewer = ReviewerSelection(type: "specific", command: Self.oldCommand)
        return settings
    }

    static let auditChanges: [SettingsAuditChange] = [
        .value(name: "maxAttempts", oldValue: "3", newValue: "9"),
        .value(name: "maxParallelAgents", oldValue: "2", newValue: "7"),
        .secret(name: "review.reviewer.command"),
    ]

    static func request(_ edits: [HarnessSettingEdit], person: String = Self.person) -> HarnessRequest {
        HarnessRequest(version: HarnessRequest.currentVersion, id: UUID(),
                       command: .changeSettings(edits), actor: .human(person))
    }

    static func handler(_ ledger: Ledger, settings: HarnessSettings = Self.initialSettings) -> HarnessRequestHandler {
        HarnessRequestHandler(ledger: ledger, settings: settings) { _, _ in
            .rejected("A settings request must be handled as a settings change, not an unrelated operation.")
        }
    }

    static func send(_ request: HarnessRequest, to handler: HarnessRequestHandler) async throws -> HarnessReply {
        try await withHangGuard("Answering settings request \(request.id)") {
            await handler.handle(request)
        }
    }

    static func expectAccepted(_ reply: HarnessReply, at location: Testing.SourceLocation = #_sourceLocation) {
        if case .rejected(let reason) = reply.outcome {
            Issue.record("Expected an accepted settings change; rejected for: \(reason)", sourceLocation: location)
        }
    }

    static func rejection(_ reply: HarnessReply, for request: HarnessRequest,
                          at location: Testing.SourceLocation = #_sourceLocation) throws -> String {
        #expect(reply.id == request.id, sourceLocation: location)
        let reason: String? = switch reply.outcome {
        case .rejected(let reason): reason
        case .result: nil
        }
        return try #require(reason, "Expected the settings request to be rejected.", sourceLocation: location)
    }

    static func names(_ label: String, key: String, in reason: String) -> Bool {
        reason.localizedCaseInsensitiveContains(label) || reason.localizedCaseInsensitiveContains(key)
    }

    static func settingsAudits(_ records: [RecordedEvent]) -> [(id: UUID, by: Participant, changes: [SettingsAuditChange])] {
        records.compactMap { record in
            guard case .settingsChanged(let id, let changes) = record.event.kind else { return nil }
            return (id, record.event.by, changes)
        }
    }

    static func containsSecret(_ marker: String, in json: Any) -> Bool {
        switch json {
        case let fields as [String: Any]:
            return fields.contains { Self.containsSecret(marker, in: $0.key) || Self.containsSecret(marker, in: $0.value) }
        case let items as [Any]:
            return items.contains { Self.containsSecret(marker, in: $0) }
        case let text as String:
            if text.contains(marker) { return true }
            guard let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8) else { return false }
            return decoded.contains(marker)
        default:
            return false
        }
    }
}
