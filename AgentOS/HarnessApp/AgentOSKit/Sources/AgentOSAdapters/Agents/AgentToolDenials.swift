enum AgentToolDenials {
    static func networkInstallCommands(shellNetworkEnforced: Bool) -> [String] {
        let installs = ["npm install", "npm i", "yarn add", "pnpm add", "pip install", "pip3 install",
                        "gem install", "brew install"]
        return shellNetworkEnforced ? installs : installs + ["curl", "wget"]
    }
}
