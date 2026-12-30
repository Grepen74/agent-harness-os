// API: InProcessHarnessClientConnection exposes snapshot() (state.asOf, tickets, evidence references),
// the existing exclusive records(after:limit:) cursor, liveOutput(node:run:from:) in bytes,
// and evidenceContents(_:). It is a HarnessClientConnection usable by HarnessLedgerSession.
// For criterion 6, the suite exercises the repository inspector's Ledger tab through that session;
// the reviewer checks the app window's construction and injection of the connection.

import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_283Tests {
    @Test func snapshotPairsCurrentWorkingStateAndTicketsWithTheLedgerPosition() async throws {
        let fixture = try Fixture()
        let (spec, ticket, created) = try await fixture.adoptTicket()
        let connection = fixture.connect()

        let original = await connection.snapshot()
        #expect(original.state.asOf == created.position)
        #expect(original.state.nodes[spec.id]?.spec == spec)
        #expect(original.tickets == [ticket])

        async let duringAppend = connection.snapshot()
        let appended = try await fixture.ledger.append([
            LedgerEvent(node: spec.id, by: .reconciler, kind: .phaseChanged(to: .ready))
        ])
        let changed = try #require(appended.last)
        let concurrent = await duringAppend
        #expect(concurrent.state.asOf == created.position || concurrent.state.asOf == changed.position)
        let expectedPhase: Phase = concurrent.state.asOf == created.position ? .specified : .ready
        #expect(concurrent.state.nodes[spec.id]?.phase == expectedPhase,
                "The phase must match the snapshot's position, whichever read wins.")

        await fixture.tracker.edit(ticket.key, title: "Updated ticket title", description: ticket.description,
                                   acceptanceCriteria: ticket.acceptanceCriteria, blockedBy: ticket.blockedBy)
        let latest = await connection.snapshot()
        #expect(latest.state.asOf == changed.position)
        #expect(latest.state.nodes[spec.id]?.phase == .ready)
        #expect(latest.tickets.first(where: { $0.key == ticket.key })?.title == "Updated ticket title")
        #expect(original.state.nodes[spec.id]?.phase == .specified)
    }

    @Test func pagingFromASnapshotCollectsTheWholeGrowingTailExactlyOnceInAppendOrder() async throws {
        let fixture = try Fixture()
        _ = try await fixture.append(["Already in snapshot", "Also in snapshot"])
        let connection = fixture.connect()
        let snapshot = await connection.snapshot()
        var cursor = snapshot.state.asOf
        var received: [RecordedEvent] = []

        let first = try await fixture.append(["Copper marker", "Marble marker", "Cedar marker"])
        let firstPage = await connection.records(after: cursor, limit: 2)
        Self.expectRecords(firstPage, Array(first.prefix(2)))
        received += firstPage
        cursor = firstPage.last?.position ?? cursor

        let second = try await fixture.append(["Maple marker", "Silver marker"])
        let nextPage = await connection.records(after: cursor, limit: 2)
        Self.expectRecords(nextPage, Array(first.suffix(1)) + Array(second.prefix(1)))
        received += nextPage
        cursor = nextPage.last?.position ?? cursor

        let third = try await fixture.append(["Granite marker"])
        let lastPage = await connection.records(after: cursor, limit: 10)
        received += lastPage
        Self.expectRecords(received, first + second + third)
        let atEnd = await connection.records(after: lastPage.last?.position ?? cursor, limit: 10)
        #expect(atEnd.isEmpty)
    }

    @Test func aNewConnectionResumesFromTheSavedPositionWithoutReplayOrGaps() async throws {
        let fixture = try Fixture()
        _ = try await fixture.append(["Already in snapshot"])
        let previouslyRead = try await fixture.append(["Last seen before disconnect"])
        let prior = fixture.connect()
        let savedPosition = await prior.snapshot().state.asOf
        #expect(savedPosition == previouslyRead.last?.position)

        let missed = try await fixture.append(["Missed while away", "Also missed while away"])
        let reopenedLedger = try Ledger(store: fixture.store)
        let rejoined: any HarnessClientConnection = InProcessHarnessClientConnection(
            ledger: reopenedLedger, tracker: fixture.tracker.adapter, storage: fixture.storage)
        Self.expectRecords(await rejoined.records(after: savedPosition, limit: 10), missed)
    }

    @Test func runningAgentOutputResumesAtTheReturnedByteOffset() async throws {
        let fixture = try Fixture()
        defer { fixture.removeArtifacts() }
        let (spec, _, _) = try await fixture.adoptTicket()
        let run: RunID = "live-implementer"
        try await fixture.ledger.append([
            LedgerEvent(node: spec.id, by: .reconciler, kind: .runStarted(run: run, role: .implementer))
        ])
        let log = try #require(try fixture.artifacts.liveFile(named: AgentLog.fileName(node: spec.id, run: run)))
        let prefix = Data("started caf\u{00E9}\n".utf8)
        let progress = Data("working\n".utf8)
        try AgentLog.appendChecked(prefix + progress, to: log)
        let connection = fixture.connect()

        let initial = try await connection.liveOutput(node: spec.id, run: run, from: 0)
        #expect(initial.bytes == prefix + progress)
        #expect(initial.nextOffset == UInt64(prefix.count + progress.count))
        let within = try await connection.liveOutput(node: spec.id, run: run, from: UInt64(prefix.count))
        #expect(within.bytes == progress)
        #expect(within.nextOffset == initial.nextOffset)

        let added = Data("still running\n".utf8)
        try AgentLog.appendChecked(added, to: log)
        let resumed = try await connection.liveOutput(node: spec.id, run: run, from: initial.nextOffset)
        #expect(resumed.bytes == added)
        #expect(resumed.nextOffset == UInt64(prefix.count + progress.count + added.count))
        let atEnd = try await connection.liveOutput(node: spec.id, run: run, from: resumed.nextOffset)
        #expect(atEnd.bytes.isEmpty)
        #expect(atEnd.nextOffset == resumed.nextOffset)
    }

    @Test func snapshotReferencesCheckEvidenceAndTheConnectionReadsTheReferencedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.removeArtifacts() }
        let (spec, _, _) = try await fixture.adoptTicket()
        let bytes = Data([0x00, 0xFF, 0x0A, 0x2A])
        let name = "precheck.log"
        let artifact = try fixture.artifacts.put(named: name, contents: bytes)
        let evidence = Evidence(
            check: "Pre-check", passed: true, summary: "Checks passed", specHash: spec.specHash,
            builtBy: "builder", checkedBy: "checker", artifactPath: artifact.path,
            artifactSHA256: artifact.sha256, commit: "checked-commit")
        try await fixture.ledger.append([
            LedgerEvent(node: spec.id, by: .agent(run: evidence.checkedBy, role: .verifier),
                        kind: .evidenceRecorded(evidence))
        ])
        let connection = fixture.connect()
        let snapshot = await connection.snapshot()

        let reference = try #require(snapshot.evidence.first { $0.node == spec.id && $0.check == evidence.check },
                                     "The snapshot must identify the work node and check that own the evidence.")
        #expect(reference.relativePath == "artifacts/\(name)")
        #expect(try await connection.evidenceContents(reference) == bytes)
    }

    @Test @MainActor func repositoryLedgerTabListsAppendedRecordsOnceInNewestFirstLedgerOrder() async throws {
        let fixture = try Fixture()
        let markers = ["Copper marker", "Marble marker", "Cedar marker", "Silver marker"]
        let original = try await fixture.append(Array(markers.prefix(1)))

        let control = HarnessViewModel()
        await HarnessLedgerSession(view: control, source: fixture.ledger).refresh()
        try #require(try Self.visibleMarkers(in: control, from: markers) == [markers[0]],
                     "The existing repository tab and shared renderer must show the control row.")

        let view = HarnessViewModel()
        let session = HarnessLedgerSession(view: view, source: fixture.connect())
        await session.refresh()
        Self.expectRecords(view.ledgerPage.records, original)

        let appended = try await fixture.append(Array(markers.dropFirst()))
        await session.refresh()
        await session.refresh()
        Self.expectRecords(view.ledgerPage.records, Array((original + appended).reversed()))
        #expect(try Self.visibleMarkers(in: view, from: markers) == Array(markers.reversed()))
    }

    @Test @MainActor func repositoryLedgerTabCanRevealAllRecordsWithoutRepeatsAcrossPages() async throws {
        let fixture = try Fixture()
        let view = HarnessViewModel()
        let session = HarnessLedgerSession(view: view, source: fixture.connect())
        let original = try await fixture.append((0..<view.ledgerPage.limit).map { "Recorded \($0)" })
        await session.refresh()
        let appended = try await fixture.append(["Later record", "Latest record"])
        await session.refresh()

        try #require(view.ledgerPage.canShowOlder, "The new records extend history beyond the first page.")
        await view.ledgerPage.showOlder()
        Self.expectRecords(view.ledgerPage.records, Array((original + appended).reversed()))
        #expect(!view.ledgerPage.canShowOlder)
    }

    private static func expectRecords(
        _ actual: [RecordedEvent], _ expected: [RecordedEvent], at location: SourceLocation = #_sourceLocation
    ) {
        #expect(actual.map(\.position) == expected.map(\.position), sourceLocation: location)
        #expect(actual.map(\.hash) == expected.map(\.hash), sourceLocation: location)
    }

    @MainActor private static func visibleMarkers(in model: HarnessViewModel, from markers: [String]) throws -> [String] {
        let pane = RepositoryInspectorPane(selection: .constant(.ledger)).environment(model)
        let image = try RenderedUI.image(of: pane, size: CGSize(width: 1100, height: 640))
        return try RenderedUI.lines(in: image)
            .sorted { $0.box.midY > $1.box.midY }
            .compactMap { line in markers.first { RenderedUI.shows($0, in: line.text) } }
    }

    private struct Fixture {
        let store = InMemoryLedgerStore()
        let ledger: Ledger
        let tracker = LocalTracker(project: "WORK", store: nil)
        let storage = FileManager.default.temporaryDirectory.appending(path: "GH_283-\(UUID().uuidString)")

        var artifacts: FileArtifactStore { FileArtifactStore(directory: storage.appending(path: "artifacts")) }

        init() throws { ledger = try Ledger(store: store) }

        func connect() -> any HarnessClientConnection {
            InProcessHarnessClientConnection(ledger: ledger, tracker: tracker.adapter, storage: storage)
        }

        func adoptTicket() async throws -> (NodeSpec, Ticket, RecordedEvent) {
            let ticket = await tracker.createTicket(title: "Work item", description: "Track checkout updates",
                                                     acceptanceCriteria: ["Display the current state"], by: .human("Pat"))
            let spec = NodeSpec(id: "wn-\(ticket.key)", kind: .leaf, title: ticket.title,
                                intent: ticket.description, acceptanceCriteria: ticket.acceptanceCriteria)
            let records = try await ledger.append([
                LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: ticket.key))
            ])
            return (spec, ticket, try #require(records.first))
        }

        func append(_ markers: [String]) async throws -> [RecordedEvent] {
            try await ledger.append(markers.enumerated().map { index, marker in
                LedgerEvent(node: nil, by: .human("Pat"), kind: .signalRejected(
                    ticket: "WORK-1", command: .retry, reason: marker), at: Date(timeIntervalSince1970: -Double(index)))
            })
        }

        func removeArtifacts() { try? FileManager.default.removeItem(at: storage) }
    }
}
