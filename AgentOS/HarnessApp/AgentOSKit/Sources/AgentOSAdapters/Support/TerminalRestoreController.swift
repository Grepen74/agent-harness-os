import Foundation

@MainActor
public protocol TerminalSessionDriving: AnyObject {
    func openShell(in directory: URL) throws
    func runAgent(_ argv: [String], onExit: @escaping @MainActor () -> Void) throws
}

@MainActor
public final class TerminalRestoreController {
    private let repository: URL
    private let launchStore: TerminalAgentLaunchStore
    private weak var terminal: (any TerminalSessionDriving)?
    private var opened = false

    public init(repository: URL, launchStore: TerminalAgentLaunchStore, terminal: any TerminalSessionDriving) {
        self.repository = repository
        self.launchStore = launchStore
        self.terminal = terminal
    }

    public func setTerminalSelected(_ selected: Bool) throws {
        guard selected, !opened else { return }
        guard let terminal else { throw POSIXError(.ENOTCONN) }
        let savedLaunch = Result { try launchStore.readRecord() }
        try terminal.openShell(in: repository)
        opened = true
        guard let saved = try savedLaunch.get() else { return }
        try terminal.runAgent([saved.launch.executable] + saved.launch.arguments) { [launchStore] in
            do {
                try launchStore.clear(id: saved.id)
            } catch {
                NSLog("Could not clear the restored terminal agent launch: %@", error.localizedDescription)
            }
        }
    }
}
