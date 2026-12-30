import AgentOSCore
import Foundation

public struct InProcessHarnessClientConnection: HarnessClientConnection {
    private static let artifactsFolder = "artifacts"
    private let ledger: Ledger
    private let tracker: any TrackerAdapter
    private let storage: URL
    private let handler: HarnessRequestHandler?

    public init(ledger: Ledger, tracker: any TrackerAdapter, storage: URL) {
        self.init(ledger: ledger, tracker: tracker, storage: storage, requestHandler: nil)
    }

    public init(ledger: Ledger, tracker: any TrackerAdapter, storage: URL, handler: HarnessRequestHandler) {
        self.init(ledger: ledger, tracker: tracker, storage: storage, requestHandler: handler)
    }

    private init(ledger: Ledger, tracker: any TrackerAdapter, storage: URL, requestHandler: HarnessRequestHandler?) {
        self.ledger = ledger
        self.tracker = tracker
        self.storage = storage.standardizedFileURL
        self.handler = requestHandler
    }

    public func send(_ request: HarnessRequest) async -> HarnessReply {
        guard let handler else {
            return HarnessReply(id: request.id, outcome: .rejected("This connection is read-only."))
        }
        return await handler.handle(request)
    }

    public func currentSettings() async -> HarnessSettings? { await handler?.currentSettings() }

    public var ledgerID: UUID { ledger.ledgerID }

    public func records(after position: Int, limit: Int) async -> [RecordedEvent] {
        await ledger.records(after: position, limit: limit)
    }

    public func pageSnapshot(node: NodeID?, kind: LedgerEventKind?, limit: Int) async -> LedgerPageSnapshot {
        await ledger.pageSnapshot(node: node, kind: kind, limit: limit)
    }

    public func historySnapshot() async -> LedgerHistorySnapshot {
        await ledger.historySnapshot()
    }

    public func workingState() async -> WorkingState {
        await ledger.workingState()
    }

    public func snapshot() async -> HarnessClientSnapshot {
        let tickets = await tracker.contextTickets()
        let state = await ledger.workingState()
        let evidence: [HarnessClientEvidenceReference] = state.creationOrder.flatMap { id in
            (state.nodes[id]?.evidence ?? []).compactMap { evidence in
                guard let relativePath = evidencePath(evidence, in: state.storagePaths) else { return nil }
                return HarnessClientEvidenceReference(
                    node: id, check: evidence.check, relativePath: relativePath)
            }
        }
        return HarnessClientSnapshot(state: state, tickets: tickets, evidence: evidence)
    }

    public func liveOutput(node: NodeID, run: RunID, from offset: UInt64) async throws -> HarnessClientLiveOutput {
        let name = AgentLog.fileName(node: node, run: run)
        guard !name.contains("/") else { throw CocoaError(.fileReadInvalidFileName) }
        let url = try artifactURL(relativePath: "\(Self.artifactsFolder)/\(name)")
        let file = try FileHandle(forReadingFrom: url)
        defer { file.closeFile() }

        let end = try file.seekToEnd()
        guard offset < end else { return HarnessClientLiveOutput(bytes: Data(), nextOffset: offset) }
        try file.seek(toOffset: offset)
        let bytes = try file.read(upToCount: Int(clamping: end - offset)) ?? Data()
        return HarnessClientLiveOutput(bytes: bytes, nextOffset: offset + UInt64(bytes.count))
    }

    public func evidenceContents(_ reference: HarnessClientEvidenceReference) async throws -> Data {
        let state = await ledger.workingState()
        guard state.nodes[reference.node]?.evidence.contains(where: {
            $0.check == reference.check && evidencePath($0, in: state.storagePaths) == reference.relativePath
        }) == true else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try Data(contentsOf: artifactURL(relativePath: reference.relativePath))
    }

    private func evidencePath(_ evidence: Evidence, in storagePaths: StoragePaths) -> String? {
        let path = storagePaths.resolve(evidence.artifactPath)
        let prefix = storage.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relativePath = String(path.dropFirst(prefix.count))
        guard relativePath.hasPrefix(Self.artifactsFolder + "/"), Self.isRelativePath(relativePath) else { return nil }
        return relativePath
    }

    private static func isRelativePath(_ path: String) -> Bool {
        !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private func artifactURL(relativePath: String) throws -> URL {
        guard relativePath.hasPrefix(Self.artifactsFolder + "/"), Self.isRelativePath(relativePath) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let root = storage.resolvingSymlinksInPath().appending(path: Self.artifactsFolder, directoryHint: .isDirectory)
        let url = storage.appending(path: relativePath).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/") else { throw CocoaError(.fileReadNoPermission) }
        return url
    }
}
