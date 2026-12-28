import Foundation

/// The shell owned by a repository window, independent of which inspector tab is open.
@MainActor
public protocol RepositoryTerminal: AnyObject {
    func start() throws
    func send(_ text: String) throws
    /// Sends input exactly as a terminal emulator encoded it, for example the escape sequence of an arrow key.
    func send(bytes: [UInt8]) throws
    func paste() throws
    func drop(fileURLs: [URL]) throws
    /// Delivers the recent raw shell output once, then every later chunk, to one terminal emulator.
    /// A later call replaces the earlier receiver.
    func attachOutput(_ receive: @escaping @MainActor ([UInt8]) -> Void)
    /// Sets the window size, in character cells, that the shell and the programs it runs see.
    func resize(columns: Int, rows: Int)
    var displayedText: String { get }
    func close()
}
