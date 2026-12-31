/// Recognizes simple command segments and literal paths. Shell expansion and commands that hide
/// their effects are left to the after-run checks, not executed or interpreted here.
struct GuardShellEffects {
    private(set) var destructiveGit = false
    private(set) var mutations: [GuardToolCall] = []
    private(set) var disallowedHost: String?

    init(_ command: String, network: AgentNetworkAccess? = nil) {
        var words: [String] = []
        var redirect: Token?
        for token in Self.tokens(command) + [.separator] {
            switch token {
            case .separator:
                inspect(words, network: network)
                words.removeAll()
                redirect = nil
            case .output, .otherRedirect:
                redirect = token
            case .word(let word):
                if redirect == .output {
                    if word != "/dev/null" {
                        mutations.append(.init(kind: .write, targetPaths: [word]))
                    }
                } else if redirect == nil {
                    words.append(word)
                }
                redirect = nil
            }
        }
    }

    private mutating func inspect(_ words: [String], network: AgentNetworkAccess?) {
        var arguments = words[...]
        while let first = arguments.first,
              first == "command" || first.contains("=") && !first.contains("/") {
            arguments.removeFirst()
        }
        guard let executable = arguments.popFirst()?.split(separator: "/").last else { return }
        if let network, disallowedHost == nil {
            disallowedHost = GuardShellNetwork.hosts(executable: executable, arguments: arguments)
                .first { !network.allows(host: $0) }
        }
        switch executable {
        case "git":
            destructiveGit = destructiveGit || Self.isDestructiveGit(Self.gitSubcommand(arguments))
        case "rm", "mv":
            var paths: [String] = []
            var options = true
            while let argument = arguments.popFirst() {
                if options, argument == "--" {
                    options = false
                } else if options, executable == "mv", argument == "-t" || argument == "--target-directory" {
                    if let target = arguments.popFirst() { paths.append(target) }
                } else if options, executable == "mv", argument.hasPrefix("--target-directory=") {
                    paths.append(String(argument.dropFirst("--target-directory=".count)))
                } else if !options || !argument.hasPrefix("-") || argument == "-" {
                    paths.append(argument)
                }
            }
            if !paths.isEmpty {
                mutations.append(.init(kind: executable == "rm" ? .delete : .move, targetPaths: paths))
            }
        default: break
        }
    }

    static func gitSubcommand(_ arguments: ArraySlice<String>) -> ArraySlice<String> {
        var arguments = arguments
        while let option = arguments.first, option.hasPrefix("-") {
            arguments.removeFirst()
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"].contains(option) {
                _ = arguments.popFirst()
            }
        }
        return arguments
    }

    private static func isDestructiveGit(_ arguments: ArraySlice<String>) -> Bool {
        var arguments = arguments
        switch arguments.popFirst() {
        case "push", "clean", "switch", "worktree", "update-ref", "rebase": return true
        case "reset": return arguments.prefix { $0 != "--" }.contains("--hard")
        case "branch":
            return arguments.prefix { $0 != "--" }.contains {
                $0 == "--delete" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && ($0.contains("d") || $0.contains("D")))
            }
        case "checkout":
            let options = arguments.prefix { $0 != "--" }
            return options.contains { ["-b", "-B", "--orphan", "-d", "--detach"].contains($0) }
                || !options.isEmpty && (options.count == arguments.count || arguments.last == "--")
        default: return false
        }
    }

    private enum Token: Equatable {
        case word(String), separator, output, otherRedirect
    }

    private static func tokens(_ command: String) -> [Token] {
        var characters = command.makeIterator()
        var current = characters.next()
        var tokens: [Token] = []
        var word = ""
        var started = false
        var quote: Character?

        func flush() {
            if started { tokens.append(.word(word)) }
            word = ""
            started = false
        }

        while let character = current {
            current = characters.next()
            if character == "\\", quote != "'", let next = current {
                if next != "\n" {
                    if quote == "\"" && !["$", "`", "\"", "\\"].contains(next) { word.append(character) }
                    word.append(next)
                    started = true
                }
                current = characters.next()
            } else if let open = quote {
                if character == open { quote = nil }
                else { word.append(character) }
            } else {
                switch character {
                case "'", "\"": quote = character; started = true
                case "#" where !started:
                    while current != nil && current != "\n" { current = characters.next() }
                case _ where character == ">" || character == "<" || (character == "&" && current == ">"):
                    if !word.isEmpty && word.allSatisfy(\.isASCII) && word.allSatisfy(\.isNumber) {
                        word = ""
                        started = false
                    }
                    flush()
                    if character == "&" { current = characters.next() }
                    if current == character || character == "&" && current == ">" { current = characters.next() }
                    let duplicatesDescriptor = current == "&"
                    if duplicatesDescriptor || character == ">" && current == "|" { current = characters.next() }
                    tokens.append(character == "<" || duplicatesDescriptor ? .otherRedirect : .output)
                case "\n", ";", "&", "|", "(", ")": flush(); tokens.append(.separator)
                case _ where character.isWhitespace: flush()
                default: word.append(character); started = true
                }
            }
        }
        flush()
        return tokens
    }
}
