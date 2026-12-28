import Foundation

/// Receives lifecycle events from one terminal, in order, and persists its resumable launch.
public final class TerminalAgentLaunchRecorder {
    private let store: TerminalAgentLaunchStore
    private var active: (pid: Int32, id: UUID)?
    private var closing = false

    public init(storageDirectory: URL) {
        store = TerminalAgentLaunchStore(directory: storageDirectory)
    }

    public func savedLaunch() throws -> TerminalAgentLaunch? {
        try store.load()
    }

    public func processStarted(pid: Int32, executable: String, arguments: [String], isForeground: Bool) throws {
        guard !closing, isForeground, let tool = TerminalAgentLaunch.toolName(for: executable) else { return }
        let record = TerminalAgentLaunchStore.Record(id: UUID(), launch: TerminalAgentLaunch(tool: tool, arguments: arguments))
        try store.save(record)
        active = (pid, record.id)
    }

    public func processExited(pid: Int32) throws {
        guard !closing, let active, active.pid == pid else { return }
        try store.clear(id: active.id)
        self.active = nil
    }

    public func terminalWillClose() {
        closing = true
    }
}
