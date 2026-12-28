/// The shell owned by a repository window, independent of which inspector tab is open.
@MainActor
public protocol RepositoryTerminal: AnyObject {
    func start() throws
    func send(_ text: String) throws
    var displayedText: String { get }
    func close()
}
