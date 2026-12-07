import AppKit
import SwiftUI
import Vision

/// Renders views to images and reads their text, for UI tests and UI evidence. Windows stay hidden and the screen
/// is never captured. Images are drawn onto opaque white: views draw on a transparent background, and text
/// recognition reads nothing from black text on transparent pixels.
@MainActor
public enum RenderedUI {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// `view` in light mode at `size`.
    public static func image<Content: View>(of view: Content, size: CGSize) throws -> CGImage {
        let hosting = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .light))
        hosting.frame = CGRect(origin: .zero, size: size)
        return try image(of: hosting)
    }

    /// An AppKit view as it is now, e.g. an `NSHostingView` a test keeps to capture again after a change.
    public static func image(of view: NSView) throws -> CGImage {
        _ = NSApplication.shared
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            throw Failure(description: "The view has no size to render: \(view.bounds.size)")
        }
        var window: NSWindow?
        if view.window == nil {
            let hidden = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            hidden.isReleasedWhenClosed = false
            hidden.appearance = NSAppearance(named: .aqua)
            hidden.contentView = view
            window = hidden
        }
        defer {
            window?.contentView = nil
            window?.close()
        }
        view.layoutSubtreeIfNeeded()
        view.window?.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw Failure(description: "No bitmap for a view of size \(view.bounds.size)")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let drawn = bitmap.cgImage else { throw Failure(description: "The view drew no image") }
        return try onWhite(drawn)
    }

    /// A recognised line of text.
    public struct Line: Sendable {
        public let text: String
        /// Normalised to the whole image, with the origin at the bottom left, like Vision's boxes.
        public let box: CGRect

        /// Whether `other` covers most of this line or this line most of `other`: the same text read twice.
        func overlaps(_ other: Line) -> Bool {
            let shared = box.intersection(other.box)
            guard !shared.isNull else { return false }
            let smaller = min(box.width * box.height, other.box.width * other.box.height)
            return shared.width * shared.height > 0.5 * smaller
        }

        /// Whether `other` is a piece of this line's row: its middle lies within this line, which is no taller.
        func sharesRow(with other: Line) -> Bool {
            (box.minY...box.maxY).contains(other.box.midY) && box.height <= 1.5 * other.box.height
        }
    }

    /// The text recognised in `image`, one entry per line, in the order of `lines(in:)`.
    public static func text(in image: CGImage) throws -> [String] {
        try lines(in: image).map(\.text)
    }

    /// The lines recognised in `image`, top to bottom, then any lines only a second reading found.
    /// Since macOS 27.2 accurate recognition skips text unpredictably: most small text in a large, mostly empty
    /// image (for example every value in a detail grid), and now and then a short word. So this reads the part of
    /// `image` that isn't blank, which finds nearly everything, and then the whole image for words the first
    /// reading skipped. Recognition also scales a tall image down and then misreads small text ("guesswork" as
    /// "auesswork"), so tall content is read again in overlapping bands: a band's complete reading of a line
    /// replaces the scaled-down one, and adds a line no other reading found.
    public static func lines(in image: CGImage) throws -> [Line] {
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let content = inkRect(of: image, margin: 16), content != whole else { return try read(image, area: whole) }
        var lines = try read(image, area: content)
        for band in bands(of: content) {
            for line in try read(image, area: band) where isInside(line, band: band, content: content, image: image) {
                let matches = lines.indices.filter { lines[$0].overlaps(line) }
                // A fragment, or a reading that spans several lines, would reorder or merge text: keep the first.
                // A whole line read where the first reading split it in pieces replaces those pieces.
                if matches.isEmpty {
                    lines.append(line)
                } else if matches.count == 1, line.box.width >= 0.8 * lines[matches[0]].box.width {
                    lines[matches[0]] = line
                } else if matches.count > 1, matches.allSatisfy({ line.sharesRow(with: lines[$0]) }) {
                    lines[matches[0]] = line
                    for index in matches.dropFirst().reversed() { lines.remove(at: index) }
                }
            }
        }
        for line in try read(image, area: whole) where !lines.contains(where: { $0.overlaps(line) }) {
            lines.append(line)
        }
        return lines
    }

    /// Overlapping bands no taller than `maxBandHeight` or than `content` is wide; none when `content` fits in one.
    private static func bands(of content: CGRect) -> [CGRect] {
        let height = min(content.width, maxBandHeight).rounded(), overlap: CGFloat = 200
        guard content.height > height * 1.25 else { return [] }
        var bands: [CGRect] = []
        var top = content.minY
        while top < content.maxY {
            let band = CGRect(x: content.minX, y: top, width: content.width,
                              height: min(height, content.maxY - top))
            bands.append(band)
            if band.maxY >= content.maxY { break }
            top = band.maxY - overlap
        }
        return bands
    }

    /// Pixels. Recognition still scales a band as tall as a wide pane down and skips small text in it.
    private static let maxBandHeight: CGFloat = 1_200

    /// Whether `line` lies clear of a cut edge of `band`, so the band read it whole.
    private static func isInside(_ line: Line, band: CGRect, content: CGRect, image: CGImage) -> Bool {
        let height = CGFloat(image.height), margin: CGFloat = 8
        let top = (1 - line.box.maxY) * height, bottom = (1 - line.box.minY) * height
        return (band.minY <= content.minY || top >= band.minY + margin)
            && (band.maxY >= content.maxY || bottom <= band.maxY - margin)
    }

    private static func read(_ image: CGImage, area: CGRect) throws -> [Line] {
        guard let cropped = image.cropping(to: area) else { throw Failure(description: "Couldn't crop to \(area)") }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        // Under load the recognition runtime now and then fails a request (`e5rtError`); a new handler reads fine.
        for attempt in 1... {
            do {
                try VNImageRequestHandler(cgImage: cropped).perform([request])
                break
            } catch where attempt < 3 {
                continue
            }
        }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return Line(text: text, box: CGRect(
                x: (area.minX + box.minX * area.width) / width,
                y: (height - area.maxY + box.minY * area.height) / height,
                width: box.width * area.width / width,
                height: box.height * area.height / height))
        }
    }

    /// The text `view` shows at `size`, one line per recognised line.
    public static func text<Content: View>(of view: Content, size: CGSize) throws -> String {
        try text(in: image(of: view, size: size)).joined(separator: "\n")
    }

    /// Whether recognised `text` shows `expected`. Ignores case and whitespace: recognition sometimes drops or
    /// adds a space, for example reading a picker value "All kinds" as "Allkinds". Also allows the misreads it
    /// makes in text that differs every run, such as run ids and times: "0" and "O" count as the same, as do
    /// "1", "l" and "I", "b" and "6", and Cyrillic letters that look like Latin ones ("е" and "e"). In 8 or more
    /// characters one letter inside a word may be read as another ("Ledger" as "Ledder"). Other digits,
    /// punctuation and letters next to them must match, so "GH-68" never shows "GH-69" and "Control-A" never
    /// shows "Control-B".
    public static func shows(_ expected: String, in text: String) -> Bool {
        func folded(_ character: Character) -> Character {
            switch Character(character.lowercased()) {
            case "o", "о": "0"
            case "l", "i", "|", "і": "1"
            case "b": "6"
            case "а": "a"
            case "е": "e"
            case "с": "c"
            case "р": "p"
            case "х": "x"
            case "у": "y"
            case let lower: lower
            }
        }
        let read = text.filter { !$0.isWhitespace }.map(folded)
        // Decided on the original text: removing spaces and folding letters into digits would move word edges.
        // Names that differ by a letter of their own ("Control-A", "Reviewer B") stay distinct.
        let original = Array(expected)
        let wanted = original.indices.filter { !original[$0].isWhitespace }.map { index in
            (character: folded(original[index]),
             insideWord: original[index].isLetter && index > 0 && index < original.count - 1
                 && original[index - 1].isLetter && original[index + 1].isLetter)
        }
        guard !wanted.isEmpty else { return true }
        guard read.count >= wanted.count else { return false }
        let allowedMisreads = wanted.count >= 8 ? 1 : 0
        return (0...(read.count - wanted.count)).contains { start in
            var misreads = 0
            for (offset, letter) in wanted.enumerated() where read[start + offset] != letter.character {
                guard letter.insideWord, misreads < allowedMisreads else { return false }
                misreads += 1
            }
            return true
        }
    }

    /// PNG data to write as UI evidence or a snapshot.
    public static func png(_ image: CGImage) throws -> Data {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure(description: "Couldn't encode the image as PNG")
        }
        return data
    }

    /// The part of `image` that isn't (nearly) white, plus `margin`, in pixels from the top left; nil when blank.
    /// Also finds marks text recognition skips, such as a lone "–": since macOS 27.2 it no longer reads one.
    public static func inkRect(of image: CGImage, margin: Int = 0) -> CGRect? {
        let width = image.width, height = image.height
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: whole)
        let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width * 4
            for x in 0..<width {
                let i = row + x * 4
                if pixels[i] < 245 || pixels[i + 1] < 245 || pixels[i + 2] < 245 {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX - margin, y: minY - margin, width: maxX - minX + 1 + 2 * margin,
                      height: maxY - minY + 1 + 2 * margin).intersection(whole)
    }

    private static func onWhite(_ image: CGImage) throws -> CGImage {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(description: "No drawing context for \(image.width)×\(image.height)")
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard let opaque = context.makeImage() else { throw Failure(description: "Couldn't draw onto white") }
        return opaque
    }
}
