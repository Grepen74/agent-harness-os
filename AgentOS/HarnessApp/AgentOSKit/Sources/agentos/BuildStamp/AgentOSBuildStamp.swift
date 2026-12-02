import PackagePlugin

@main
struct AgentOSBuildStamp: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let package = context.package.directoryURL
        let output = context.pluginWorkDirectoryURL
        let generator = package.appending(path: "Sources/agentos/BuildStamp/generate.sh")
        // Git status can change without any Swift inputs changing.
        return [.prebuildCommand(
            displayName: "Stamp agentos build",
            executable: .init(fileURLWithPath: "/bin/sh"),
            arguments: [generator.path, package.path, output.path],
            outputFilesDirectory: output
        )]
    }
}
