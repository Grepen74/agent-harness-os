import Foundation

public struct TestFileRestoration: Sendable {
    public let directory: URL
    public let restoredFiles: [String]
    public let takenPaths: [String]

    public init(directory: URL, restoredFiles: [String] = [], takenPaths: [String] = []) {
        self.directory = directory
        self.restoredFiles = restoredFiles
        self.takenPaths = takenPaths
    }
}
