// API: AgentOSAdapters.TerminalPasteHandler handles the Terminal tab's Paste action
// from an NSPasteboard and its Drop action from file URLs. Each action finishes
// sending typed input before it returns, using the supplied input sink.
// Manual review: verify the tab's Cmd-V and drop wiring and the parent GH-35
// criterion 2's reference to copilot-sidekick as design prior art.

import AgentOSAdapters
import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite @MainActor
struct GH_248Tests {
    @Test func commandVPastesTextWithoutAddingReturn() throws {
        try Self.withFixture { fixture in
            let text = "  Notes for caf\u{00E9}: $HOME  "
            try #require(fixture.pasteboard.setString(text, forType: .string))

            let typed = try fixture.captureInput { try $0.paste(from: fixture.pasteboard) }
            #expect(typed == text)
        }
    }

    @Test func commandVWritesClipboardImageAsPNGAndTypesItsQuotedPathWithoutReturn() throws {
        try Self.withFixture { fixture in
            let tiff = try Self.imageData(as: .tiff)
            try #require(fixture.pasteboard.setData(tiff, forType: .tiff))
            let clipboardData = try #require(fixture.pasteboard.data(forType: .tiff))
            let original = try Self.pixels(in: clipboardData)
            try #require(original[0].redComponent > 0.9 && original[0].blueComponent < 0.1)
            try #require(original[1].blueComponent > 0.9 && original[1].redComponent < 0.1)

            let typed = try fixture.captureInput { try $0.paste(from: fixture.pasteboard) }
            let temporaryPaths = try FileManager.default.subpathsOfDirectory(atPath: fixture.temporary.path)
            let output = try #require(
                temporaryPaths.map { fixture.temporary.appending(path: $0) }
                    .first { Self.shellQuoted($0) == typed },
                "Expected one quoted absolute path under the external temporary directory, with no Return; got \(typed.debugDescription)"
            )
            #expect(output.pathExtension.lowercased() == "png")
            let data = try Data(contentsOf: output)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetType(source).map { $0 as String } == UTType.png.identifier)
            for (pasted, saved) in zip(original, try Self.pixels(in: data)) {
                #expect(abs(saved.redComponent - pasted.redComponent) < 0.05)
                #expect(abs(saved.greenComponent - pasted.greenComponent) < 0.05)
                #expect(abs(saved.blueComponent - pasted.blueComponent) < 0.05)
                #expect(abs(saved.alphaComponent - pasted.alphaComponent) < 0.05)
            }
        }
    }

    @Test func commandVPastesFinderImagePathsAsSpaceSeparatedQuotedInputWithoutReturn() throws {
        try Self.withFixture { fixture in
            let first = fixture.repository.appending(path: "first image.png")
            let second = fixture.root.appending(path: "second's $image.png")
            let png = try Self.imageData(as: .png)
            for url in [first, second] {
                try png.write(to: url)
            }
            // Finder copies file URLs, not the contents of the images.
            try #require(fixture.pasteboard.writeObjects([first as NSURL, second as NSURL]))
            let copiedURLs = try #require(fixture.pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL])
            try #require(copiedURLs.map(\.path) == [first.path, second.path])

            let typed = try fixture.captureInput { try $0.paste(from: fixture.pasteboard) }
            #expect(typed == [first, second].map(Self.shellQuoted).joined(separator: " "))
        }
    }

    @Test func droppingFilesTypesSpaceSeparatedQuotedPathsWithoutReturn() throws {
        try Self.withFixture { fixture in
            let first = fixture.repository.appending(path: "design notes.txt")
            let second = fixture.root.appending(path: "build (draft).log")
            try Data("notes".utf8).write(to: first)
            try Data("log".utf8).write(to: second)

            let typed = try fixture.captureInput { try $0.drop(fileURLs: [first, second]) }
            #expect(typed == [first, second].map(Self.shellQuoted).joined(separator: " "))
        }
    }

    private struct Fixture {
        let root: URL
        let repository: URL
        let temporary: URL
        let pasteboard: NSPasteboard

        @MainActor
        func captureInput(_ action: (TerminalPasteHandler) throws -> Void) throws -> String {
            let before = try repositoryContents()
            var input = ""
            let handler = TerminalPasteHandler(repository: repository, temporaryDirectory: temporary) {
                input += $0
            }
            try action(handler)
            let after = try repositoryContents()
            #expect(after == before, "Paste or drop created, removed, or modified entries in the repository")
            return input
        }

        private enum Entry: Equatable {
            case directory
            case file(Data)
        }

        private func repositoryContents() throws -> [String: Entry] {
            let paths = try FileManager.default.subpathsOfDirectory(atPath: repository.path)
            var entries: [String: Entry] = [:]
            for path in paths {
                let url = repository.appending(path: path)
                let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                entries[path] = isDirectory ? .directory : .file(try Data(contentsOf: url))
            }
            return entries
        }
    }

    private static func withFixture(_ run: (Fixture) throws -> Void) throws {
        let files = FileManager.default
        let base = ProcessInfo.processInfo.environment["TMPDIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory
        let root = base.resolvingSymlinksInPath()
            .appending(path: "GH_248-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { #expect(throws: Never.self) { try files.removeItem(at: root) } }
        let repository = root.appending(path: "Repository", directoryHint: .isDirectory)
        let temporary = root.appending(path: "Temporary Images", directoryHint: .isDirectory)
        let nested = repository.appending(path: "sources", directoryHint: .isDirectory)
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false)
        try Data("existing repository content".utf8).write(to: nested.appending(path: "original.txt"))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        try run(Fixture(root: root, repository: repository, temporary: temporary, pasteboard: pasteboard))
    }

    private static func imageData(as format: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 6, bitsPerPixel: 24
        ))
        let pixels = try #require(bitmap.bitmapData)
        let redThenBlue: [UInt8] = [255, 0, 0, 0, 0, 255]
        for (index, byte) in redThenBlue.enumerated() {
            pixels[index] = byte
        }
        return try #require(bitmap.representation(using: format, properties: [:]))
    }

    private static func pixels(in data: Data) throws -> [NSColor] {
        let bitmap = try #require(NSBitmapImageRep(data: data))
        try #require(bitmap.pixelsWide == 2 && bitmap.pixelsHigh == 1)
        return try (0..<2).map { column in
            try #require(bitmap.colorAt(x: column, y: 0)?.usingColorSpace(.sRGB))
        }
    }

    private static func shellQuoted(_ url: URL) -> String {
        "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
