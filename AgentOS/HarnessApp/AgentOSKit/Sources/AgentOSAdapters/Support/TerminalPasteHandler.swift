import AppKit

/// Converts clipboard contents and dropped files to terminal input without submitting it.
@MainActor
public struct TerminalPasteHandler {
    private let repository: URL
    private let temporaryDirectory: URL
    private let sendInput: (String) throws -> Void

    public init(repository: URL, temporaryDirectory: URL, sendInput: @escaping (String) -> Void) {
        self.init(sending: sendInput, repository: repository, temporaryDirectory: temporaryDirectory)
    }

    init(sending sendInput: @escaping (String) throws -> Void, repository: URL,
         temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.repository = repository
        self.temporaryDirectory = temporaryDirectory
        self.sendInput = sendInput
    }

    public func paste(from pasteboard: NSPasteboard) throws {
        if let files = pasteboard.readObjects(forClasses: [NSURL.self],
                                              options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !files.isEmpty {
            try drop(fileURLs: files)
        } else if NSImage.canInit(with: pasteboard) {
            guard let image = NSImage(pasteboard: pasteboard)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw Failure.invalidImage
            }
            try drop(fileURLs: [saveImage(png)])
        } else if let text = pasteboard.string(forType: .string) {
            try sendInput(text)
        } else {
            throw Failure.unsupportedClipboard
        }
    }

    public func drop(fileURLs: [URL]) throws {
        guard !fileURLs.isEmpty, fileURLs.allSatisfy(\.isFileURL) else { throw Failure.invalidFileURLs }
        try sendInput(fileURLs.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " "))
    }

    private func saveImage(_ data: Data) throws -> URL {
        let directory = temporaryDirectory.resolvingSymlinksInPath()
        var relationship: FileManager.URLRelationship = .other
        try FileManager.default.getRelationship(&relationship,
            ofDirectoryAt: repository.resolvingSymlinksInPath(), toItemAt: directory)
        guard relationship == .other else { throw Failure.temporaryDirectoryInsideRepository }
        let file = directory.appending(path: "AgentOS-paste-\(UUID().uuidString).png")
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }

    private enum Failure: LocalizedError {
        case unsupportedClipboard, invalidImage, invalidFileURLs, temporaryDirectoryInsideRepository

        var errorDescription: String? {
            switch self {
            case .unsupportedClipboard: "Copy text, an image, or files first."
            case .invalidImage: "The clipboard image could not be converted to PNG."
            case .invalidFileURLs: "Select local files to insert their paths."
            case .temporaryDirectoryInsideRepository: "Clipboard images need a temporary folder outside the repository."
            }
        }
    }
}
