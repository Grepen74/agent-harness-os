import Foundation

/// Finds literal destinations of common clients, without running the shell or resolving names.
enum GuardShellNetwork {
    static func hosts(executable: Substring, arguments: ArraySlice<String>) -> [String] {
        switch executable {
        case "curl":
            let operands = targets(arguments, valueOptions: [
                "-A", "-b", "-c", "-d", "-e", "-F", "-H", "-m", "-o", "-T", "-u", "-X",
                "--cacert", "--connect-timeout", "--cookie", "--cookie-jar", "--data", "--data-ascii",
                "--data-binary", "--data-raw", "--data-urlencode", "--form", "--header", "--limit-rate",
                "--max-redirs", "--max-time", "--output", "--output-dir", "--referer", "--request",
                "--retry", "--retry-delay", "--retry-max-time", "--upload-file", "--user", "--user-agent",
            ], destinationOptions: ["--url", "-x", "--proxy", "--preproxy", "--doh-url"])
            return operands.compactMap(webHost)
        case "wget":
            let operands = targets(arguments, valueOptions: [
                "-A", "-i", "-O", "-P", "-R", "-t", "-T", "-U", "-w",
                "--directory-prefix", "--header", "--input-file", "--limit-rate", "--output-document",
                "--post-data", "--post-file", "--referer", "--timeout", "--tries", "--user", "--user-agent",
            ])
            return operands.compactMap(webHost)
        case "nc":
            guard !arguments.prefix(while: { $0 != "--" }).contains(where: {
                $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("U")
            }) else { return [] }
            let operands = targets(arguments, valueOptions: ["-i", "-p", "-s", "-w", "-X"],
                                   destinationOptions: ["-x"], operandLimit: 2)
            return operands.dropLast().compactMap(endpointHost)
        case "ssh":
            let operands = targets(arguments, valueOptions: [
                "-b", "-B", "-c", "-D", "-E", "-F", "-I", "-i", "-L", "-l", "-m", "-O", "-o",
                "-p", "-R", "-S", "-W", "-w",
            ], destinationOptions: ["-J"], operandLimit: 1)
            return operands.flatMap { $0.split(separator: ",") }.compactMap { endpointHost(String($0)) }
        case "ftp", "telnet":
            let operands = targets(arguments, valueOptions: ["-P", "-l", "-s", "-o", "-r"], operandLimit: 1)
            return operands.compactMap(endpointHost)
        case "scp", "rsync":
            let options: Set<String> = executable == "scp"
                ? ["-c", "-D", "-F", "-i", "-l", "-o", "-P", "-S", "-X"]
                : ["-B", "-e", "-f", "-M", "-T", "--exclude", "--exclude-from", "--include",
                   "--include-from", "--filter", "--files-from", "--rsh", "--rsync-path", "--port", "--timeout"]
            return targets(arguments, valueOptions: options).compactMap(remoteHost)
        case "git":
            var args = GuardShellEffects.gitSubcommand(arguments)
            guard let subcommand = args.popFirst(), subcommand == "clone" || subcommand == "ls-remote" else {
                return []
            }
            let operands = targets(args, valueOptions: [
                "-b", "-c", "-j", "-o", "-u", "--branch", "--config", "--depth", "--filter", "--jobs", "--origin",
                "--reference", "--reference-if-able", "--separate-git-dir", "--shallow-exclude", "--shallow-since",
                "--template", "--upload-pack",
            ], operandLimit: 1)
            return operands.compactMap(remoteHost)
        default:
            return inlineHosts(executable: executable, arguments: arguments)
        }
    }

    private static func targets(_ arguments: ArraySlice<String>, valueOptions: Set<String>,
                                destinationOptions: Set<String> = [], operandLimit: Int = .max) -> [String] {
        var args = arguments
        var options = true
        var operands = 0
        var results: [String] = []
        while let argument = args.popFirst() {
            if options, argument == "--" {
                options = false
            } else if options, argument.hasPrefix("-"), argument != "-" {
                let option = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(option[0])
                if destinationOptions.contains(name) || valueOptions.contains(name) {
                    let value = option.count == 2 ? String(option[1]) : args.popFirst()
                    if let value, destinationOptions.contains(name) { results.append(value) }
                } else if !argument.hasPrefix("--") {
                    var short = argument.dropFirst()
                    while let flag = short.popFirst() {
                        let name = "-\(flag)"
                        guard destinationOptions.contains(name) || valueOptions.contains(name) else { continue }
                        let value = short.isEmpty ? args.popFirst() : String(short)
                        if let value, destinationOptions.contains(name) { results.append(value) }
                        break
                    }
                }
            } else {
                results.append(argument)
                operands += 1
                if operands == operandLimit { break }
            }
        }
        return results
    }

    private static func urlHost(_ target: String) -> String? {
        guard let url = URLComponents(string: target), let scheme = url.scheme, scheme.lowercased() != "file",
              let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    private static func endpointHost(_ target: String) -> String? {
        if target.contains("://") { return urlHost(target) }
        guard !target.hasPrefix("/"), !target.hasPrefix("."),
              !target.contains("/") else { return nil }
        let address = target.split(separator: "@").last ?? target[...]
        if !address.hasPrefix("["), address.filter({ $0 == ":" }).count > 1 {
            return urlHost("ssh://[\(address)]")
        }
        return urlHost("ssh://\(target)")
    }

    private static func webHost(_ target: String) -> String? {
        if target.contains("://") { return urlHost(target) }
        guard !target.hasPrefix("/"), !target.hasPrefix(".") else { return nil }
        return urlHost("http://\(target)")
    }

    private static func remoteHost(_ target: String) -> String? {
        if target.contains("://") { return urlHost(target) }
        // In scp-style destinations, a colon before any slash separates the host from the remote path.
        guard let endpoint = target.prefixMatch(of: #/((?:[^/\s:@]+@)?(?:\[[^\]]+\]|[^/\s:]+)):/#) else {
            return nil
        }
        return endpointHost(String(endpoint.1))
    }

    private static func inlineHosts(executable: Substring, arguments: ArraySlice<String>) -> [String] {
        let flags: Set<String>
        switch executable {
        case "python", "python2", "python3", "pypy", "pypy3", "sh", "bash", "zsh", "fish", "dash", "ksh":
            flags = ["-c"]
        case let name where name.wholeMatch(of: #/python[23](?:\.[0-9]+)+/#) != nil:
            flags = ["-c"]
        case "node", "nodejs", "bun": flags = ["-e", "--eval", "-p", "--print"]
        case "ruby", "perl": flags = ["-e", "-E"]
        case "php": flags = ["-r"]
        case "deno": flags = ["eval"]
        default: return []
        }
        var args = arguments
        var hosts: [String] = []
        while let argument = args.popFirst(), argument != "--" {
            let option = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let code: String?
            if let name = option.first, flags.contains(String(name)) {
                code = option.count == 2 ? String(option[1]) : args.popFirst()
            } else if argument.count > 2, flags.contains(String(argument.prefix(2))) {
                code = String(argument.dropFirst(2))
            } else {
                code = nil
            }
            if let code {
                let urls = code.matches(of: #/[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\s"'`<>(){}]+/#)
                hosts.append(contentsOf: urls.compactMap { urlHost(String($0.output)) })
                if executable != "ruby" && executable != "perl" { break }
            } else if !argument.hasPrefix("-") {
                break
            }
        }
        return hosts
    }
}
