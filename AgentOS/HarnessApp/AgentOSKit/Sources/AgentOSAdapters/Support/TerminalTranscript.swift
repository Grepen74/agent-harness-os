/// Scrollback for a line-oriented terminal, including the shell's prompt redraws.
struct TerminalTranscript {
    private enum Escape {
        case none, start, csi, osc(Int?), oscEnd
    }

    private var escape = Escape.none
    private var parameters = ""
    private var pendingUTF8: [UInt8] = []
    private var history = ""
    private var line: [Unicode.Scalar] = []
    private var column = 0
    var expectedAgentExit: [UInt8]?
    /// Whether the running program asked for pasted text to be marked (DEC private mode 2004).
    private(set) var bracketedPaste = false

    var text: String { history + String(String.UnicodeScalarView(line)) }

    @discardableResult
    mutating func append(_ bytes: ArraySlice<UInt8>) -> Bool {
        let expectedExit = expectedAgentExit
        pendingUTF8.append(contentsOf: bytes)
        var end = pendingUTF8.count
        if let lead = pendingUTF8.suffix(4).lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let byte = pendingUTF8[lead]
            let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            if end - lead < length { end = lead }
        }
        let decoded = String(decoding: pendingUTF8[..<end], as: UTF8.self)
        pendingUTF8.removeFirst(end)
        for scalar in decoded.unicodeScalars { consume(scalar) }
        if history.utf8.count > 240_000 {
            history = String(decoding: history.utf8.suffix(200_000).drop(while: { $0 & 0xC0 == 0x80 }), as: UTF8.self)
        }
        return expectedExit != nil && expectedAgentExit == nil
    }

    private mutating func consume(_ scalar: Unicode.Scalar) {
        switch escape {
        case .start:
            escape = switch scalar {
            case "[": .csi
            case "]": .osc(0)
            default: .none
            }
        case .csi:
            if (0x40...0x7E).contains(scalar.value) {
                applyCSI(scalar)
                parameters = ""
                escape = .none
            } else if parameters.utf8.count < 64 {
                parameters.unicodeScalars.append(scalar)
            }
        case let .osc(matched):
            if scalar == "\u{7}" {
                if let expected = expectedAgentExit, matched == expected.count {
                    expectedAgentExit = nil
                }
                escape = .none
            } else if scalar == "\u{1B}" {
                escape = .oscEnd
            } else if let matched, let expected = expectedAgentExit, matched < expected.count,
                      scalar.value == expected[matched] {
                escape = .osc(matched + 1)
            } else {
                escape = .osc(nil)
            }
        case .oscEnd: escape = scalar == "\\" ? .none : .osc(nil)
        case .none:
            switch scalar {
            case "\u{1B}": escape = .start
            case "\r": column = 0
            case "\n":
                history += String(String.UnicodeScalarView(line)) + "\n"
                line.removeAll(keepingCapacity: true)
                column = 0
            case "\u{8}": column = max(column - 1, 0)
            case "\t":
                for _ in 0..<(8 - column % 8) { write(" ") }
            case let printable where printable.value >= 32 && printable.value != 127:
                write(printable)
            default: break
            }
        }
    }

    private mutating func write(_ scalar: Unicode.Scalar) {
        guard column < 16_384 else { return }
        if column < line.count {
            line[column] = scalar
        } else {
            line.append(contentsOf: repeatElement(" ", count: column - line.count))
            line.append(scalar)
        }
        column += 1
    }

    private mutating func applyCSI(_ command: Unicode.Scalar) {
        let amount = min(max(Int(parameters) ?? 1, 1), 16_384)
        switch command {
        case "C": column = min(column + amount, 16_384)
        case "D": column = max(column - amount, 0)
        case "G": column = amount - 1
        case "h", "l":
            if parameters.hasPrefix("?"), parameters.dropFirst().split(separator: ";").contains("2004") {
                bracketedPaste = command == "h"
            }
        case "K":
            switch parameters {
            case "", "0":
                if column < line.count { line.removeSubrange(column...) }
            case "1":
                for index in 0..<min(column + 1, line.count) { line[index] = " " }
            case "2": line.removeAll(keepingCapacity: true)
            default: break
            }
        default: break
        }
    }
}
